import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math';

import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../models/acp_active_model.dart';
import '../models/acp_agent_config_preferences.dart';
import '../models/acp_authentication.dart';
import '../models/acp_background_work.dart';
import '../models/acp_client_capabilities.dart' as cap;
import '../models/acp_content.dart';
import '../models/acp_copilot_fusion.dart';
import '../models/acp_elicitation.dart';
import '../models/acp_elicitation_questions.dart';
import '../models/acp_handoff.dart';
import '../models/acp_initial_config_options.dart';
import '../models/acp_json.dart';
import '../models/acp_mcp_server.dart';
import '../models/acp_model_provider_override.dart';
import '../models/acp_peer.dart';
import '../models/acp_permission_policy.dart';
import '../models/acp_protocol.dart';
import '../models/acp_provider.dart';
import '../models/acp_quota.dart';
import '../models/acp_recent_session.dart';
import '../models/acp_saved_chat.dart';
import '../models/acp_session_cursors.dart';
import '../models/acp_session_keys.dart';
import '../models/acp_session_state.dart';
import '../models/acp_session_workspace.dart';
import '../models/acp_terminal_display.dart';
import '../models/acp_timeline.dart';
import '../models/acp_tool_meta.dart';
import '../models/acp_tool_subject.dart';
import '../models/acp_updates.dart';
import '../models/acp_usage_limit.dart';
import '../models/acp_writer_lease.dart';
import '../models/agent_outdated_restart.dart';
import '../models/mcp_ui.dart';
import '../models/monkeymux_acp_bridge.dart';
import '../models/remote_multiplexer.dart';
import '../models/utf16_prefix.dart';
import 'acp_agent_config_store.dart';
import 'acp_auth_browser_service.dart';
import 'acp_auth_status_tracker.dart';
import 'acp_background_work_tracker.dart';
import 'acp_bridge_connector.dart';
import 'acp_client.dart';
import 'acp_client_capability_service.dart';
import 'acp_concurrency_policy.dart';
import 'acp_copilot_event_bridge.dart';
import 'acp_executable_probe.dart';
import 'acp_history_load_worker.dart';
import 'acp_history_pages.dart';
import 'acp_json_rpc_connection.dart';
import 'acp_late_picture_loader.dart';
import 'acp_mcp_over_acp_bridge.dart';
import 'acp_mcp_server_service.dart';
import 'acp_model_provider_store.dart';
import 'acp_provider_service.dart';
import 'acp_quota_tracker.dart';
import 'acp_recent_sessions_service.dart';
import 'acp_saved_chat_store.dart';
import 'acp_session_page_cache.dart';
import 'acp_side_chat.dart';
import 'acp_telemetry.dart';
import 'acp_telemetry_adapter.dart';
import 'acp_transport.dart';
import 'acp_workspace_instructions_store.dart';
import 'background_ingest_pace.dart';
import 'diagnostics_log_service.dart';
import 'host_agent_features_service.dart';
import 'monetization_service.dart';
import 'monkeymux_acp_bridge_service.dart';
import 'monkeymux_installer_service.dart';
import 'monkeymux_service.dart';
import 'serial_task_queue.dart';
import 'ssh_service.dart';
import 'telemetry_service.dart';
import 'user_engagement.dart';

/// Completes a Continue handoff. Until called, queued input stays on hold.
typedef AcpResumeDecision = Future<void> Function({required bool committed});

/// What came of [AcpSessionManager.rewindSession]: a safe error, or null when
/// the history was removed.
///
/// `mayHaveRemoved` also holds when a request got no answer, since the agent
/// may still remove the history. Whoever asked in order to edit a message
/// should then keep its text.
typedef AcpRewindResult = ({AcpSessionError? error, bool mayHaveRemoved});

/// Result of a request to start or reconnect a live ACP session.
@immutable
sealed class AcpSessionLaunchResult {
  const AcpSessionLaunchResult();
}

/// The requested live session started (or was already live) successfully.
@immutable
final class AcpSessionLaunchStarted extends AcpSessionLaunchResult {
  /// Creates a successful launch result.
  const AcpSessionLaunchStarted(this.key);

  /// Stable key of the started session.
  final AcpSessionKey key;
}

/// The free concurrency limit blocked the requested transition.
///
/// The caller must resolve this in the UI by stopping/replacing one of the
/// blocking sessions or unlocking [AcpConcurrencyRequiresChoice.requiredFeature].
/// Domain code never navigates or shows a paywall.
@immutable
final class AcpSessionLaunchBlocked extends AcpSessionLaunchResult {
  /// Creates a blocked launch result.
  const AcpSessionLaunchBlocked(this.decision);

  /// The concurrency choice the user must make.
  final AcpConcurrencyRequiresChoice decision;
}

/// The error of a background reconnect that was not wanted when its turn
/// came: the app was locked, or `stillWanted` on
/// [AcpSessionManager.reconnectSession] said no.
///
/// Retrying later is safe.
const acpBackgroundReconnectDeferred = AcpSessionError(
  kind: AcpSessionErrorKind.cancelled,
  message: 'The background attach was put off.',
  retryable: true,
);

/// The error of a background reconnect of a session the user or the app lock
/// detached, including one the lock detached as its load ended.
///
/// It should not be retried: the user opens the window when they want it.
const acpBackgroundReconnectCancelled = AcpSessionError(
  kind: AcpSessionErrorKind.cancelled,
  message: 'The background attach was cancelled.',
);

/// The requested launch failed with a safe, categorized error.
@immutable
final class AcpSessionLaunchFailed extends AcpSessionLaunchResult {
  /// Creates a failed launch result.
  const AcpSessionLaunchFailed(
    this.key,
    this.error, {
    this.terminalAuthentication,
  });

  /// Key of the session that failed, when one was allocated.
  final AcpSessionKey? key;

  /// Safe failure description.
  final AcpSessionError error;

  /// Interactive login the user chose to complete a `terminal` sign-in method.
  ///
  /// When present, the caller runs it and, after a zero exit status, starts
  /// the launch again so the agent is reconnected and reinitialized.
  final AcpTerminalAuthLaunch? terminalAuthentication;
}

/// Why a session that was already open in a chat could not be set up.
///
/// Kept by [AcpSessionManager.setupFailure] under the key the chat showed,
/// so the chat can say what went wrong and start it again with
/// [AcpSessionManager.retrySetup].
@immutable
final class AcpSetupFailure {
  /// Creates a setup failure.
  const AcpSetupFailure({
    required this.error,
    required this.providerLabel,
    this.terminalAuthentication,
    this.returnedPromptCount = 0,
  });

  /// Safe failure description.
  final AcpSessionError error;

  /// Prompts sent while it was set up. They were never sent to the agent,
  /// and are handed back to the chat's composer ([takeReturnedPrompts]).
  final int returnedPromptCount;

  /// Label of the agent that failed to start.
  final String providerLabel;

  /// Interactive login the user chose, to run before trying again.
  final AcpTerminalAuthLaunch? terminalAuthentication;
}

/// Aggregate, immutable snapshot of every tracked ACP session.
@immutable
final class AcpSessionManagerState {
  /// Creates a manager state snapshot.
  ///
  /// [sessions] is defensively copied into an unmodifiable list.
  AcpSessionManagerState({
    List<AcpSessionState> sessions = const <AcpSessionState>[],
    this.selectedKey,
  }) : sessions = List<AcpSessionState>.unmodifiable(sessions);

  /// All tracked sessions, ordered by creation time.
  final List<AcpSessionState> sessions;

  /// Canonical value of the currently selected session, if any.
  final String? selectedKey;

  /// Returns the session state for [keyValue], if tracked.
  AcpSessionState? byKeyValue(String keyValue) =>
      sessions.firstWhereOrNullValue(keyValue);

  /// The currently selected session state, if any.
  AcpSessionState? get selected =>
      selectedKey == null ? null : byKeyValue(selectedKey!);

  /// Keys of remote mux windows that count against the concurrency limit.
  ///
  /// A local detach does not stop the provider, so it must not free a slot.
  Set<String> get liveSessionKeyValues => {
    for (final session in sessions)
      if (session.isOpenMuxWindow) session.key.value,
  };

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpSessionManagerState &&
          selectedKey == other.selectedKey &&
          listEquals(sessions, other.sessions);

  @override
  int get hashCode => Object.hash(selectedKey, Object.hashAll(sessions));
}

extension _FirstWhereOrNull on List<AcpSessionState> {
  AcpSessionState? firstWhereOrNullValue(String keyValue) {
    for (final session in this) {
      if (session.key.value == keyValue) return session;
    }
    return null;
  }
}

/// Shared display for terminals no capability service knows about.
final ValueListenable<AcpTerminalDisplay?> _unknownTerminalDisplay =
    ValueNotifier<AcpTerminalDisplay?>(null);

/// Factory creating an [AcpAuthBrowserSession] for [hostId] during an active
/// `agent` authentication flow.
typedef AcpAuthBrowserSessionFactory = AcpAuthBrowserSession Function(
  int hostId,
);

/// Manages multiple simultaneous ACP sessions across hosts and providers.
///
/// Each session runs in an isolated failure domain: one failed SSH connection,
/// bridge, or provider can never tear down unrelated sessions. Transcript
/// content is never logged. It lives in each session's in-memory timeline and,
/// for idle sessions, in the encrypted copies of an [AcpSavedChatStore], from
/// which a session continues after the app restarts.
class AcpSessionManager {
  /// Creates a session manager.
  AcpSessionManager({
    required AcpBridgeConnector connector,
    required AcpRecentSessionsService recentSessions,
    required bool Function() isProUnlocked,
    AcpWindowOrigin? Function(int connectionId)? windowOrigin,
    bool Function(AcpWindowOrigin origin, AcpSessionKey key)? ownsWindow,
    AcpWorkspaceInstructionsStore? workspaceInstructions,
    AcpMcpServerService? mcpServerService,
    AcpCustomProviderLookup? customProviders,
    AcpModelProviderStore? modelProviders,
    AcpAgentConfigStore? agentConfig,
    AcpSavedChatStore? savedChats,
    AcpAuthBrowserSessionFactory? authBrowserSessionFactory,
    AcpConcurrencyPolicy concurrencyPolicy = const AcpConcurrencyPolicy(),
    DiagnosticsLogger? diagnostics,
    AcpTelemetrySink telemetry = const NoopAcpTelemetrySink(),
    DateTime Function() clock = DateTime.now,
    Duration detachedTurnPollInterval = const Duration(seconds: 3),
    Duration? sessionLoadReplayIdleGap = const Duration(seconds: 2),
    Duration abandonedLoadQuietLimit = const Duration(seconds: 15),
    Duration authStatusRefreshWait = acpAuthStatusRefreshWait,
    Duration handoffRetryBaseDelay = const Duration(seconds: 1),
    Duration streamCoalesceInterval = defaultStreamCoalesceInterval,
    Duration savedChatDelay = const Duration(seconds: 3),
    Duration catchUpStep = const Duration(seconds: 2),
    int maxDetachedTimelineBytes = defaultMaxDetachedTimelineBytes,
    String Function()? idempotencyKeyFactory,
  }) : _connector = connector,
       _windowOrigin = windowOrigin,
       _ownsWindow = ownsWindow,
       _recentSessions = recentSessions,
       _isProUnlocked = isProUnlocked,
       _workspaceInstructions = workspaceInstructions,
       _mcpServerService = mcpServerService,
       _customProviders = customProviders,
       _modelProviders = modelProviders,
       _agentConfig = agentConfig,
       _savedChats = savedChats,
       _authBrowserSessionFactory =
           authBrowserSessionFactory ?? ((_) => AcpAuthBrowserSession()),
       _policy = concurrencyPolicy,
       _diagnostics = diagnostics ?? DiagnosticsLogService.instance,
       _telemetry = telemetry,
       _clock = clock,
       _detachedTurnPollInterval = detachedTurnPollInterval,
       _sessionLoadReplayIdleGap = sessionLoadReplayIdleGap,
       _abandonedLoadQuietLimit = abandonedLoadQuietLimit,
       _authStatusRefreshWait = authStatusRefreshWait,
       _handoffRetryBaseDelay = handoffRetryBaseDelay,
       _streamCoalesceInterval = streamCoalesceInterval,
       _savedChatDelay = savedChatDelay,
       _catchUpStep = catchUpStep,
       _maxDetachedTimelineBytes = maxDetachedTimelineBytes,
       _idempotencyKeyFactory = idempotencyKeyFactory ?? const Uuid().v4;

  /// Default frame-aligned coalescing window for routine streaming message
  /// chunks before emitting an updated timeline snapshot.
  static const defaultStreamCoalesceInterval = Duration(milliseconds: 16);

  /// Default global cross-session memory budget (48 MiB) for timelines kept by
  /// detached/offscreen session controllers.
  static const defaultMaxDetachedTimelineBytes = 48 * 1024 * 1024;

  final AcpBridgeConnector _connector;
  final AcpWindowOrigin? Function(int connectionId)? _windowOrigin;
  final bool Function(AcpWindowOrigin origin, AcpSessionKey key)? _ownsWindow;

  AcpWindowOrigin? _captureOrigin(int? connectionId) {
    if (connectionId == null) return null;
    // Keep an explicit target even if it has gone away. A missing connection
    // must fail validation instead of selecting the first login on the host.
    return _windowOrigin?.call(connectionId) ??
        (
          connectionId: connectionId,
          backend: null,
          workspace: null,
          projectIdentity: null,
        );
  }

  bool _originCurrent(AcpWindowOrigin? origin) =>
      origin == null ||
      _windowOrigin == null ||
      _windowOrigin(origin.connectionId) == origin;

  void _requireCurrentOrigin(AcpWindowOrigin? origin) {
    if (!_originCurrent(origin)) {
      throw const MonkeyMuxAcpBridgeException(
        MonkeyMuxAcpBridgeErrorKind.helperUnavailable,
        'Reopen the chat in its MonkeyMux workspace before restarting.',
      );
    }
  }

  bool _canBindWindow(AcpWindowOrigin? origin, AcpSessionKey key) =>
      origin != null &&
      _originCurrent(origin) &&
      (_ownsWindow?.call(origin, key) ?? false);

  /// Rebinds a tracked chat when a terminal opens its server-owned window on
  /// a new connection, including a still-live chat that skips reconnect.
  void bindWindowConnection(AcpSessionKey key, int connectionId) {
    final controller = _controllerFor(key);
    if (controller == null || controller._replacementSessionId != null) return;
    final origin = _captureOrigin(connectionId);
    if (_canBindWindow(origin, controller._key)) controller._origin = origin;
  }

  final AcpRecentSessionsService _recentSessions;
  final bool Function() _isProUnlocked;
  final AcpWorkspaceInstructionsStore? _workspaceInstructions;
  final AcpMcpServerService? _mcpServerService;
  final AcpCustomProviderLookup? _customProviders;
  final AcpModelProviderStore? _modelProviders;
  final AcpAgentConfigStore? _agentConfig;
  final AcpSavedChatStore? _savedChats;
  final AcpAuthBrowserSessionFactory _authBrowserSessionFactory;

  AcpAuthBrowserSession _createAuthBrowserSession(int hostId) =>
      _authBrowserSessionFactory(hostId);
  final AcpConcurrencyPolicy _policy;
  final DiagnosticsLogger _diagnostics;
  final AcpTelemetrySink _telemetry;
  final DateTime Function() _clock;
  final Duration _detachedTurnPollInterval;
  final Duration? _sessionLoadReplayIdleGap;

  /// How long the bridge may send nothing before a history load that its chat
  /// detached from is given up.
  final Duration _abandonedLoadQuietLimit;
  final Duration _authStatusRefreshWait;
  final Duration _handoffRetryBaseDelay;
  final Duration _streamCoalesceInterval;

  /// How long a chat is idle before it is saved on the device.
  final Duration _savedChatDelay;

  /// How long messages that a chat missed are held back at most before those
  /// that are here are shown, so that a slow connection does not look stuck.
  final Duration _catchUpStep;
  final int _maxDetachedTimelineBytes;
  final String Function() _idempotencyKeyFactory;

  final Map<String, _SessionController> _controllers =
      <String, _SessionController>{};
  final Map<String, _BridgeAttachment> _attachments =
      <String, _BridgeAttachment>{};
  final Map<int, String> _knownHomeDirectories = <int, String>{};

  // Provisional keys a session was published under during setup, mapped to
  // the key that replaced them. A view or composer still holding the old key
  // for a moment reaches the same session. Bounded: only recent setups.
  final LinkedHashMap<String, String> _successorKeyValues =
      LinkedHashMap<String, String>();
  static const _maxSuccessorKeys = 32;

  // Session work running outside the lifecycle queue (agent setup, history
  // loads, reattaches, forks), by bridge key. An operation on one of these
  // bridges waits for it before entering the queue; nothing else does.
  final Map<String, Set<Future<void>>> _bridgeWork =
      <String, Set<Future<void>>>{};

  // Background reconnects from their call until they return.
  final Set<_BackgroundAttach> _backgroundAttaches = <_BackgroundAttach>{};

  // Saved chats read ahead of the connection to their host, by session key,
  // the one saved last first; see [loadSavedChats].
  final _readAheadChats = <String, AcpReopenedChat>{};
  final _readingAheadHosts = <int>{};
  Timer? _readAheadExpiry;

  // Whether the app is locked; see [setAppLocked].
  var _appLocked = false;

  // Setups of sessions already open in a chat that failed, by the key the
  // chat showed, with what starting them again needs. Bounded: recent only.
  final LinkedHashMap<String, _FailedSetup> _setupFailures =
      LinkedHashMap<String, _FailedSetup>();
  static const _maxSetupFailures = 16;

  // Bridges whose MonkeyMux window the user closed, or is closing. A setup
  // on one that fails ended on purpose. Bounded: bridge ids are not reused.
  final LinkedHashSet<String> _closedWindowBridges = LinkedHashSet<String>();

  // A reconnect can wait longer than the history above. Keep its close
  // until the entire request (including retries) finishes.
  final _reconnectingWindows = <Future<AcpSessionLaunchResult>, String>{};

  // Prompts that were held for a failed setup and could not run after all,
  // by session key, until that session's chat takes them back.
  final Map<String, List<_ReturnedPrompt>> _returnedPrompts =
      <String, List<_ReturnedPrompt>>{};
  final ValueNotifier<int> _returnedPromptsRevision = ValueNotifier<int>(0);

  // Concurrency slots taken by launches between their concurrency check and
  // the moment their session is tracked.
  final Set<String> _reservedSlots = <String>{};
  var _nextReservation = 0;
  Completer<void>? _reservationChange;

  // Bumped whenever a bridge gets work or is stopped, so a decision based on
  // what was looked up about it earlier can tell it went stale.
  final Map<String, int> _bridgeEpochs = <String, int>{};

  int _bridgeEpoch(AcpBridgeKey bridge) => _bridgeEpochs[bridge.value] ?? 0;

  void _touchBridge(AcpBridgeKey bridge) => _bridgeEpochs.update(
    bridge.value,
    (epoch) => epoch + 1,
    ifAbsent: () => 1,
  );
  final StreamController<AcpSessionManagerState> _stateController =
      StreamController<AcpSessionManagerState>.broadcast();
  final StreamController<AcpSessionRekey> _rekeys =
      StreamController<AcpSessionRekey>.broadcast();
  final _stops = StreamController<AcpSessionKey>.broadcast();

  /// Confirmed stops of individual chats, including when a sibling still
  /// owns the bridge. Detach, restart and controller replacement are silent.
  Stream<AcpSessionKey> get sessionStops => _stops.stream;

  /// Sessions shown under a key that changed: a setup that named its
  /// session, or a failed setup started again. Reported whether or not a
  /// chat shows the session.
  Stream<AcpSessionRekey> get sessionRekeys => _rekeys.stream;

  // Serializes lifecycle mutations so concurrency decisions always observe a
  // consistent live-session set.
  final _mutationQueue = SerialTaskQueue();

  String? _selectedKeyValue;
  AcpSessionManagerState _state = AcpSessionManagerState();
  var _disposed = false;

  /// Current aggregate state.
  AcpSessionManagerState get state => _state;

  /// Stream of aggregate state snapshots, starting with the current value.
  Stream<AcpSessionManagerState> get states async* {
    yield _state;
    yield* _stateController.stream;
  }

  /// Says how agents are started for the sessions whose agents can hand
  /// tasks to them. While it is `null`, or does not offer handoff, no session
  /// is given the handoff tools.
  AcpHandoffHost? handoffHost;

  /// Sends every attached session's bridge (or those on [hostId]) the current
  /// handoff configuration, after [handoffHost] started or stopped offering
  /// handoff.
  void refreshHandoffConfig({int? hostId}) {
    for (final controller in _controllers.values.toList(growable: false)) {
      if (hostId != null && controller._key.hostId != hostId) continue;
      unawaited(controller._configureHandoff());
    }
  }

  /// Canonical values of every currently live session.
  Set<String> get liveSessionKeyValues => state.liveSessionKeyValues;

  /// Opaque identity of this exact conversation's current attachment lease.
  /// A new controller or reattach invalidates it, even on a shared bridge.
  Object? liveSessionLease(AcpSessionKey key) {
    final controller = _controllers[key.value];
    if (_disposed ||
        _appLocked ||
        controller == null ||
        controller._disposed ||
        controller.state.key != key ||
        controller.state.status != AcpConnectionStatus.ready ||
        !controller.state.attached ||
        controller._setupStatus != null ||
        controller._isActivelyLoadingSession ||
        !identical(controller.attachment, _liveAttachment(key.bridge)) ||
        !controller.attachment.isTransportConnected) {
      return null;
    }
    return controller._attachmentLease;
  }

  final _sideChats = <AcpSideChat>{};

  /// A side chat needs a second live session. Its parent must stay connected.
  AcpConcurrencyRequiresChoice? get sideChatBlock {
    final decision = _evaluate('\u0000side');
    return decision is AcpConcurrencyRequiresChoice ? decision : null;
  }

  /// Captures the visible conversation for an independent, sheet-owned client.
  /// No session setup or prompt is written to the main bridge: even a fork
  /// would change the bridge's primary session on reconnect.
  AcpSideChat createSideChat(AcpSessionKey key) {
    final cwd = state.byKeyValue(key.value)?.cwd;
    final lease = liveSessionLease(key);
    if (cwd == null || lease == null || sideChatBlock != null) {
      throw StateError('Side chat unavailable');
    }
    late final AcpSideChat chat;
    chat = AcpSideChat(
      currentSource: () => identical(liveSessionLease(key), lease)
          ? state.byKeyValue(key.value)
          : null,
      applyProviders: _savedModelProviderApplier(
        key.hostId,
        key.providerId,
        cancelled: () =>
            !_sideChats.contains(chat) ||
            !identical(liveSessionLease(key), lease),
        requireSavedRouting: true,
      ),
      onClose: () => _sideChats.remove(chat),
      connect: (cancelled) async {
        final connector = _connector;
        if (connector is! AcpSideChatConnector || sideChatBlock != null) {
          throw StateError('Side chat unavailable');
        }
        final builtin = acpBuiltinProviderForId(key.providerId);
        final List<String> argv;
        if (builtin == null) {
          // Never launch a custom command that changed since the main chat
          // started or whose approval has been revoked.
          final resolved = await _resolveLaunch(key.providerId);
          if (resolved is! _ResolvedLaunch ||
              !listEquals(
                resolved.argv,
                _controllers[key.value]?._launchArgv,
              )) {
            throw StateError('Custom agent unavailable');
          }
          argv = resolved.argv;
        } else {
          // Keep the profile and adapter choice without passing any of the
          // main agent's automatic-approval arguments.
          final original = _controllers[key.value]!._launchArgv;
          final fallback = builtin.adapterFallbackCommand;
          if (fallback != null &&
              listEquals(original.skip(1).toList(), fallback.arguments)) {
            argv = original;
          } else {
            final base = AcpLaunchCommand(
              executable: original.first,
              arguments: builtin.launchCommand.arguments,
            );
            argv =
                (builtin.launchProfileSupport?.apply(
                          base,
                          launchProfileForSession(key),
                        ) ??
                        base)
                    .argv;
          }
        }
        if (cancelled()) throw const AcpConnectionClosedException();
        return (connector as AcpSideChatConnector).openSideChatClient(
          hostId: key.hostId,
          providerId: key.providerId,
          launchArgv: argv,
          cwd: cwd,
          cancelled: cancelled,
        );
      },
    );
    _sideChats.add(chat);
    return chat;
  }

  /// Starts a brand-new provider bridge and ACP session on [hostId].
  ///
  /// When the free concurrency limit is reached, returns
  /// [AcpSessionLaunchBlocked] without starting a bridge. Provide [replace] to
  /// first stop those live sessions and continue.
  ///
  /// When the agent requires sign-in and advertises usable methods,
  /// [chooseAuthentication] is asked how to proceed; without it, the launch
  /// fails with [AcpSessionErrorKind.authenticationRequired]. Like
  /// [confirmInstall], the chooser runs while this launch holds the lifecycle
  /// queue: an `agent` sign-in is bounded by [acpAgentAuthenticationTimeout],
  /// and a `terminal` choice returns at once so the out-of-band login runs
  /// after the launch has finished.
  ///
  /// [connectionId] targets the originating terminal's MonkeyMux workspace.
  ///
  /// [workspace] selects MCP servers and additional directories; when it is
  /// `null` (or its server list is), the default MCP servers are attached.
  ///
  /// [onSessionPublished] is called as soon as the bridge, and with it its
  /// MonkeyMux window, exists, with the key the session is tracked under
  /// while the agent initializes. That key has an empty
  /// [AcpSessionKey.acpSessionId], since the agent names the session only
  /// when `session/new` answers. Prompts sent to it wait in the session's
  /// queue and run once it is ready. The launch result carries the final key,
  /// and the provisional one keeps resolving to it.
  Future<AcpSessionLaunchResult> startNewSession({
    required int hostId,
    required String providerId,
    required String cwd,
    int? connectionId,
    MonkeyMuxInstallConfirmation? confirmInstall,
    AcpAuthenticationChooser? chooseAuthentication,
    AcpLaunchCommand? launchCommandOverride,
    String? providerLabelOverride,
    bool autoApprovePermissions = false,
    AcpPermissionPolicy? permissionPolicy,
    List<AcpSessionKey> replace = const <AcpSessionKey>[],
    AcpSessionWorkspaceOptions? workspace,
    AcpPendingHandoffContext? pendingHandoffContext,
    ValueChanged<AcpSessionKey>? onSessionPublished,
    bool Function()? stillWanted,
  }) async {
    final origin = _captureOrigin(connectionId);
    final resolvedPolicy =
        permissionPolicy ??
        (autoApprovePermissions
            ? AcpPermissionPolicy.yolo
            : await _rememberedPermissionPolicy(hostId, providerId) ??
                  AcpPermissionPolicy.ask);
    return _launchProviderSession(
      origin: origin,
      stillWanted: stillWanted,
      hostId: hostId,
      providerId: providerId,
      cwd: cwd,
      confirmInstall: confirmInstall,
      chooseAuthentication: chooseAuthentication,
      launchCommandOverride: launchCommandOverride,
      providerLabelOverride: providerLabelOverride,
      permissionPolicy: resolvedPolicy,
      preserveHostYoloPermissions: autoApprovePermissions,
      replace: replace,
      workspace: workspace,
      pendingHandoffContext: pendingHandoffContext,
      onSessionPublished: onSessionPublished,
    );
  }

  Future<AcpPermissionPolicy?> _rememberedPermissionPolicy(
    int hostId,
    String providerId,
  ) async {
    final store = _agentConfig;
    if (store == null) return null;
    try {
      return (await store.read(hostId, providerId)).permissionPolicy;
    } on Object catch (error) {
      _diagnostics.warning(
        'acp.agent_config',
        'saved_permission_policy_read_failed',
        fields: {'hostId': hostId, 'errorType': error.runtimeType},
      );
      return null;
    }
  }

  /// Starts a fresh provider bridge and loads/resumes [acpSessionId].
  ///
  /// This is used for sessions discovered from an agent's own CLI history,
  /// where the ACP session ID is known but no persistent MonkeyMux bridge has
  /// been created yet. Concurrency and install behavior match [startNewSession].
  ///
  /// [onSessionPublished] is called once the bridge exists, with the key the
  /// session is tracked under while its history loads.
  Future<AcpSessionLaunchResult> resumeProviderSession({
    required int hostId,
    required String providerId,
    required String acpSessionId,
    required String cwd,
    int? connectionId,
    MonkeyMuxInstallConfirmation? confirmInstall,
    AcpAuthenticationChooser? chooseAuthentication,
    AcpLaunchCommand? launchCommandOverride,
    String? providerLabelOverride,
    bool autoApprovePermissions = false,
    AcpPermissionPolicy? permissionPolicy,
    List<AcpSessionKey> replace = const <AcpSessionKey>[],
    AcpSessionWorkspaceOptions? workspace,
    bool unarchiveFirst = false,
    ValueChanged<AcpSessionKey>? onSessionPublished,
    bool Function()? stillWanted,
  }) => _launchProviderSession(
    origin: _captureOrigin(connectionId),
    stillWanted: stillWanted,
    hostId: hostId,
    providerId: providerId,
    cwd: cwd,
    confirmInstall: confirmInstall,
    chooseAuthentication: chooseAuthentication,
    launchCommandOverride: launchCommandOverride,
    providerLabelOverride: providerLabelOverride,
    permissionPolicy:
        permissionPolicy ??
        (autoApprovePermissions
            ? AcpPermissionPolicy.yolo
            : AcpPermissionPolicy.ask),
    preserveHostYoloPermissions: autoApprovePermissions,
    replace: replace,
    existingSessionId: acpSessionId,
    workspace: workspace,
    unarchiveFirst: unarchiveFirst,
    onSessionPublished: onSessionPublished,
  );

  /// Promotes a live MonkeyMux terminal window [windowId] into an in-place
  /// native ACP chat session, enforcing [MonetizationFeature.concurrentAcpSessions]
  /// before stopping the terminal agent.
  Future<AcpSessionLaunchResult> promoteTerminalWindowToSession({
    required int hostId,
    required String windowId,
    required String providerId,
    required String cwd,
    int? connectionId,
    MonkeyMuxInstallConfirmation? confirmInstall,
    AcpAuthenticationChooser? chooseAuthentication,
    AcpLaunchCommand? launchCommandOverride,
    String? providerLabelOverride,
    bool autoApprovePermissions = false,
    AcpPermissionPolicy? permissionPolicy,
    List<AcpSessionKey> replace = const <AcpSessionKey>[],
    AcpSessionWorkspaceOptions? workspace,
    ValueChanged<AcpSessionKey>? onSessionPublished,
  }) async {
    if (_disposed) throw const AcpConnectionClosedException();
    final promoteConnector = switch (_connector) {
      final AcpTerminalWindowPromoteConnector connector => connector,
      _ => null,
    };
    if (promoteConnector == null) {
      return const AcpSessionLaunchFailed(
        null,
        AcpSessionError(
          kind: AcpSessionErrorKind.bridgeUnavailable,
          message: 'In-place promotion to Native Chat is not available on this connection.',
        ),
      );
    }
    _telemetry.featureOpened();
    final launch = await _resolveLaunch(
      providerId,
      origin: _captureOrigin(connectionId),
      launchCommandOverride: launchCommandOverride,
    );
    if (launch is _LaunchError) {
      return AcpSessionLaunchFailed(null, launch.error);
    }
    final resolved = _withProviderLabel(
      launch as _ResolvedLaunch,
      providerLabelOverride,
    );
    final workingDirectory = await _resolveWorkingDirectory(hostId, cwd);
    if (workingDirectory.error case final error?) {
      return AcpSessionLaunchFailed(null, error);
    }
    final resolvedWorkspace = await _resolveWorkspace(
      hostId,
      cwd: workingDirectory.value!,
      options: workspace,
    );
    if (resolvedWorkspace.error case final error?) {
      return AcpSessionLaunchFailed(null, error);
    }
    final resolvedPolicy =
        permissionPolicy ??
        (autoApprovePermissions
            ? AcpPermissionPolicy.yolo
            : AcpPermissionPolicy.ask);

    return _promoteResolved(
      hostId: hostId,
      windowId: windowId,
      promoteConnector: promoteConnector,
      launch: resolved,
      cwd: workingDirectory.value!,
      workspace: resolvedWorkspace.value!,
      permissionPolicy: resolvedPolicy,
      confirmInstall: confirmInstall,
      chooseAuthentication: chooseAuthentication,
      replace: replace,
      onSessionPublished: onSessionPublished,
    );
  }

  Future<AcpSessionLaunchResult> _promoteResolved({
    required int hostId,
    required String windowId,
    required AcpTerminalWindowPromoteConnector promoteConnector,
    required _ResolvedLaunch launch,
    required String cwd,
    required _ResolvedWorkspace workspace,
    required AcpPermissionPolicy permissionPolicy,
    required MonkeyMuxInstallConfirmation? confirmInstall,
    required AcpAuthenticationChooser? chooseAuthentication,
    required List<AcpSessionKey> replace,
    required ValueChanged<AcpSessionKey>? onSessionPublished,
  }) async {
    try {
      await _stopSessions(replace, launchOrigin: launch.origin);
    } on Object catch (error) {
      return AcpSessionLaunchFailed(null, _mapBridgeError(error));
    }

    return _runOnBridges<AcpSessionLaunchResult>(
      const <AcpBridgeKey>[],
      () async {
        final decision = _evaluate('\u0000promote');
        if (_blockedByStartingLaunch(decision)) {
          return _Continue(
            _reservationsChanged().then(
              (_) => _promoteResolved(
                hostId: hostId,
                windowId: windowId,
                promoteConnector: promoteConnector,
                launch: launch,
                cwd: cwd,
                workspace: workspace,
                permissionPolicy: permissionPolicy,
                confirmInstall: confirmInstall,
                chooseAuthentication: chooseAuthentication,
                replace: const <AcpSessionKey>[],
                onSessionPublished: onSessionPublished,
              ),
            ),
          );
        }
        if (decision is AcpConcurrencyRequiresChoice) {
          return _Done(AcpSessionLaunchBlocked(decision));
        }

        final reservation = _reserveSlot();
        return _Continue(
          _promoteBridgeAndAttach(
            hostId: hostId,
            windowId: windowId,
            promoteConnector: promoteConnector,
            launch: launch,
            cwd: cwd,
            workspace: workspace,
            permissionPolicy: permissionPolicy,
            confirmInstall: confirmInstall,
            chooseAuthentication: chooseAuthentication,
            onSessionPublished: onSessionPublished,
            reservation: reservation,
          ),
        );
      },
    );
  }

  Future<AcpSessionLaunchResult> _promoteBridgeAndAttach({
    required int hostId,
    required String windowId,
    required AcpTerminalWindowPromoteConnector promoteConnector,
    required _ResolvedLaunch launch,
    required String cwd,
    required _ResolvedWorkspace workspace,
    required AcpPermissionPolicy permissionPolicy,
    required MonkeyMuxInstallConfirmation? confirmInstall,
    required AcpAuthenticationChooser? chooseAuthentication,
    required ValueChanged<AcpSessionKey>? onSessionPublished,
    required _SlotReservation reservation,
  }) async {
    final startedAt = _clock();
    try {
      if (_disposed) throw const AcpConnectionClosedException();
      _requireCurrentOrigin(launch.origin);
      final promoted = await promoteConnector.promoteTerminalWindow(
        hostId: hostId,
        origin: launch.origin,
        windowId: windowId,
        providerId: launch.providerId,
        providerLabel: launch.label,
        launchArgv: launch.argv,
        cwd: cwd,
        confirmInstall: confirmInstall,
      );
      if (_disposed) {
        await _maybeStopOrphanBridge(
          startedBridge: true,
          hostId: hostId,
          bridgeId: promoted.bridgeId,
        );
        return AcpSessionLaunchFailed(
          null,
          _mapBridgeError(const AcpConnectionClosedException()),
        );
      }

      var targetSessionId = promoted.agentSessionId;
      final resumeResolver = acpBuiltinProviderForId(launch.providerId)
          ?.resolveLegacyResumeSessionId;
      if (resumeResolver != null) {
        targetSessionId =
            await _resolveLegacyResumeSessionId(
              hostId,
              targetSessionId,
              resumeResolver,
            ).timeout(
              const AcpClientCapabilityLimits().fileTimeout,
              onTimeout: () => targetSessionId,
            ) ??
            targetSessionId;
      }

      return await _attachAndOpen(
        hostId: hostId,
        launch: launch,
        bridgeId: promoted.bridgeId,
        cwd: cwd,
        existingSessionId: targetSessionId,
        confirmInstall: confirmInstall,
        chooseAuthentication: chooseAuthentication,
        startedBridge: true,
        bridgeStartedAt: startedAt,
        permissionPolicy: permissionPolicy,
        workspace: workspace,
        onSessionPublished: onSessionPublished,
        reservation: reservation,
        hadConfirmedHistory: true,
      );
    } on Object catch (error) {
      _diagnostics.error(
        'terminal_chat_bridge',
        'promote_session_failed',
        fields: {'hostId': hostId, 'errorType': error.runtimeType},
      );
      return AcpSessionLaunchFailed(null, _mapBridgeError(error));
    } finally {
      reservation.release();
    }
  }

  Future<AcpSessionLaunchResult> _launchProviderSession({
    required int hostId,
    required String providerId,
    required String cwd,
    required AcpPermissionPolicy permissionPolicy,
    required List<AcpSessionKey> replace,
    AcpWindowOrigin? origin,
    bool preserveHostYoloPermissions = false,
    MonkeyMuxInstallConfirmation? confirmInstall,
    AcpAuthenticationChooser? chooseAuthentication,
    AcpLaunchCommand? launchCommandOverride,
    String? providerLabelOverride,
    String? existingSessionId,
    AcpSessionWorkspaceOptions? workspace,
    AcpPendingHandoffContext? pendingHandoffContext,
    bool unarchiveFirst = false,
    bool fallbackToFreshSessionOnMissing = false,
    bool hadConfirmedHistory = false,
    ValueChanged<AcpSessionKey>? onSessionPublished,
    bool Function()? stillWanted,
  }) async {
    if (_disposed) throw const AcpConnectionClosedException();
    _telemetry.featureOpened();
    // Resolving changes nothing here, so it happens outside the queue.
    final launch = await _resolveLaunch(
      providerId,
      origin: origin,
      launchCommandOverride: launchCommandOverride,
    );
    if (launch is _LaunchError) {
      return AcpSessionLaunchFailed(null, launch.error);
    }
    final resolved = _withProviderLabel(
      launch as _ResolvedLaunch,
      providerLabelOverride,
    );
    // A home-folder agent starts new sessions in ~; a resumed session keeps
    // the folder it was created in.
    final workingDirectory = await _resolveWorkingDirectory(
      hostId,
      resolved.startsInHomeDirectory && existingSessionId == null ? '~' : cwd,
    );
    if (workingDirectory.error case final error?) {
      return AcpSessionLaunchFailed(null, error);
    }
    final resolvedWorkspace = await _resolveWorkspace(
      hostId,
      cwd: workingDirectory.value!,
      options: workspace,
    );
    if (resolvedWorkspace.error case final error?) {
      return AcpSessionLaunchFailed(null, error);
    }

    return _launchResolved(
      cancelled: stillWanted == null
          ? null
          : () => _appLocked || !stillWanted(),
      hostId: hostId,
      launch: resolved,
      cwd: workingDirectory.value!,
      workspace: resolvedWorkspace.value!,
      existingSessionId: existingSessionId,
      permissionPolicy: permissionPolicy,
      preserveHostYoloPermissions: preserveHostYoloPermissions,
      confirmInstall: confirmInstall,
      chooseAuthentication: chooseAuthentication,
      replace: replace,
      unarchiveFirst: unarchiveFirst,
      fallbackToFreshSessionOnMissing: fallbackToFreshSessionOnMissing,
      hadConfirmedHistory: hadConfirmedHistory,
      pendingHandoffContext: pendingHandoffContext,
      onSessionPublished: onSessionPublished,
    );
  }

  /// Reserves a slot and sets the session up outside the queue. For project
  /// resumes, only the start result identifies the bridge that owns the chat.
  /// Delay replacement stops until that result has been checked.
  Future<AcpSessionLaunchResult> _launchResolved({
    required int hostId,
    required _ResolvedLaunch launch,
    required String cwd,
    required _ResolvedWorkspace workspace,
    required String? existingSessionId,
    required AcpPermissionPolicy permissionPolicy,
    required MonkeyMuxInstallConfirmation? confirmInstall,
    required AcpAuthenticationChooser? chooseAuthentication,
    required List<AcpSessionKey> replace,
    required ValueChanged<AcpSessionKey>? onSessionPublished,
    String? restartMode,
    bool preserveHostYoloPermissions = false,
    bool inheritPermissionPolicy = false,
    bool Function()? cancelled,
    bool unarchiveFirst = false,
    bool fallbackToFreshSessionOnMissing = false,
    bool hadConfirmedHistory = false,
    AcpPendingHandoffContext? pendingHandoffContext,
  }) async {
    final pendingStops = existingSessionId != null && launch.isProjectWorkspace
        ? replace
        : const <AcpSessionKey>[];
    try {
      if (pendingStops.isEmpty) {
        await _stopSessions(
          replace,
          launchOrigin: launch.origin,
          cancelled: cancelled,
        );
      }
    } on Object catch (error) {
      return AcpSessionLaunchFailed(null, _mapBridgeError(error));
    }

    return _runOnBridges<AcpSessionLaunchResult>(
      [for (final candidate in pendingStops) candidate.bridge],
      () async {
        if (cancelled?.call() == true) {
          return const _Done(
            AcpSessionLaunchFailed(null, acpBackgroundReconnectDeferred),
          );
        }
        final decision = _evaluate(
          existingSessionId == null ? '\u0000new' : '\u0000resume',
          replacing: pendingStops,
        );
        if (_blockedByStartingLaunch(decision)) {
          return _Continue(
            _reservationsChanged().then(
              (_) => _launchResolved(
                cancelled: cancelled,
                hostId: hostId,
                launch: launch,
                cwd: cwd,
                workspace: workspace,
                existingSessionId: existingSessionId,
                restartMode: restartMode,
                permissionPolicy: permissionPolicy,
                preserveHostYoloPermissions: preserveHostYoloPermissions,
                inheritPermissionPolicy: inheritPermissionPolicy,
                confirmInstall: confirmInstall,
                chooseAuthentication: chooseAuthentication,
                replace: pendingStops,
                unarchiveFirst: unarchiveFirst,
                fallbackToFreshSessionOnMissing:
                    fallbackToFreshSessionOnMissing,
                hadConfirmedHistory: hadConfirmedHistory,
                pendingHandoffContext: pendingHandoffContext,
                onSessionPublished: onSessionPublished,
              ),
            ),
          );
        }
        if (decision is AcpConcurrencyRequiresChoice) {
          return _Done(AcpSessionLaunchBlocked(decision));
        }

        // The bridge start, the agent's setup and any history load run
        // outside the queue, holding this slot until the session is tracked.
        return _Continue(
          _startBridgeAndSession(
            pendingStops: pendingStops,
            cancelled: cancelled,
            hostId: hostId,
            launch: launch,
            cwd: cwd,
            confirmInstall: confirmInstall,
            chooseAuthentication: chooseAuthentication,
            existingSessionId: existingSessionId,
            restartMode: restartMode,
            permissionPolicy: permissionPolicy,
            preserveHostYoloPermissions: preserveHostYoloPermissions,
            inheritPermissionPolicy: inheritPermissionPolicy,
            workspace: workspace,
            unarchiveFirst: unarchiveFirst,
            fallbackToFreshSessionOnMissing: fallbackToFreshSessionOnMissing,
            hadConfirmedHistory: hadConfirmedHistory,
            pendingHandoffContext: pendingHandoffContext,
            onSessionPublished: onSessionPublished,
            reservation: _reserveSlot(),
          ),
        );
      },
    );
  }

  /// Reconnects to an existing remote bridge and resumes/loads its ACP session.
  ///
  /// Used on app restart, host reconnect, and when opening a recent session.
  /// If the session is already live and attached, it is simply selected unless
  /// [selectOnSuccess] is false for a background preload. [restoredWindow]
  /// identifies a replacement in the workspace snapshot even on a cold app
  /// launch when neither a controller nor a Recent entry exists.
  ///
  /// [chooseAuthentication] behaves as in [startNewSession]; background
  /// preloads omit it and keep failing with an authentication-required error.
  ///
  /// Without an explicit [workspace], the session re-sends the MCP servers
  /// and additional directories it was last opened with (from its tracked
  /// controller or recent-session record), falling back to the defaults.
  ///
  /// A background preload loads the window's history on a transport of its
  /// own at a pace that leaves the UI room, until anything else waits for
  /// that bridge, such as the user opening the window or a detach, stop or
  /// close of it; see [adoptBackgroundReconnect]. Its session enters recents
  /// only once the user opens it. It never reattaches a session the user or
  /// the app lock detached ([acpBackgroundReconnectCancelled]), and never
  /// starts a bridge for a window whose bridge has gone. Just before
  /// attaching it returns [acpBackgroundReconnectDeferred] instead if the app
  /// is locked or [stillWanted], when given, says no. See [setAppLocked] for
  /// a lock that comes while it loads.
  ///
  /// A foreground reconnect can also supply [stillWanted] to revoke an
  /// automatic open before committing a replacement or starting a bridge.
  ///
  /// [verifyResume] requests a user-initiated, existing-bridge-only attach.
  /// It can undo a lock detach once unlocked. Selection is still deferred
  /// until the caller verifies the foreground. Queued prompts stay held
  /// through verification, and a user detach still wins. [onResumeReady]
  /// takes ownership of the hold for a newly attached conversation. The
  /// caller must complete the decision when its foreground handoff ends.
  Future<AcpSessionLaunchResult> reconnectSession({
    required int hostId,
    required String providerId,
    required String bridgeId,
    required String acpSessionId,
    required String cwd,
    int? connectionId,
    MonkeyMuxInstallConfirmation? confirmInstall,
    AcpAuthenticationChooser? chooseAuthentication,
    AcpLaunchCommand? launchCommandOverride,
    String? providerLabelOverride,
    bool autoApprovePermissions = false,
    AcpPermissionPolicy? permissionPolicy,
    bool selectOnSuccess = true,
    bool restoredWindow = false,
    Future<bool> Function()? verifyResume,
    ValueChanged<AcpResumeDecision>? onResumeReady,
    MonkeyMuxAcpBridgeMetadata? knownRemoteBridge,
    List<AcpSessionKey> replace = const <AcpSessionKey>[],
    AcpSessionWorkspaceOptions? workspace,
    bool takeOver = false,
    ValueChanged<AcpSessionKey>? onSessionPublished,
    bool Function()? stillWanted,
  }) {
    final background = selectOnSuccess && verifyResume == null
        ? null
        : _BackgroundAttach(
            AcpBridgeKey(host: AcpHostKey(hostId), bridgeId: bridgeId),
            sessionId: acpSessionId,
            verifyResume: verifyResume,
            stillWanted: stillWanted,
          );
    if (background != null) _backgroundAttaches.add(background);
    final result = _reconnectSession(
      origin: _captureOrigin(connectionId),
      restoredWindow: restoredWindow,
      hostId: hostId,
      providerId: providerId,
      bridgeId: bridgeId,
      acpSessionId: acpSessionId,
      cwd: cwd,
      confirmInstall: confirmInstall,
      chooseAuthentication: chooseAuthentication,
      launchCommandOverride: launchCommandOverride,
      providerLabelOverride: providerLabelOverride,
      permissionPolicy:
          permissionPolicy ??
          (autoApprovePermissions ? AcpPermissionPolicy.yolo : null),
      preserveHostYoloPermissions: autoApprovePermissions,
      selectOnSuccess: background == null,
      knownRemoteBridge: knownRemoteBridge,
      replace: replace,
      workspace: workspace,
      takeOver: takeOver,
      onSessionPublished: onSessionPublished,
      background: background,
      stillWanted: stillWanted,
    );
    return _trackWindowReconnect(
      hostId,
      bridgeId,
      background == null
          ? result
          : _finishBackgroundAttach(result, background, onResumeReady),
    );
  }

  Future<AcpSessionLaunchResult> _finishBackgroundAttach(
    Future<AcpSessionLaunchResult> result,
    _BackgroundAttach background,
    ValueChanged<AcpResumeDecision>? onResumeReady,
  ) async {
    void release() {
      _backgroundAttaches.remove(background);
      _releaseDispatch(background.held);
    }

    var handedOff = false;
    try {
      final outcome = await result;
      final controller = background.held.singleOrNull;
      final lease = controller?._attachmentLease;
      if (onResumeReady == null ||
          outcome is! AcpSessionLaunchStarted ||
          controller == null ||
          lease == null) {
        return outcome;
      }

      // Keep the hold through the caller's asynchronous theme and frame work.
      // Only the newly attached chat belongs to this handoff.
      var finished = false;
      onResumeReady(({required committed}) async {
        if (finished) return;
        finished = true;
        try {
          if (committed || _disposed || background.adopted) return;
          await _runOnBridges<void>([background.bridge], () async {
            // A later visit or a replacement lease can win while we wait.
            if (!background.adopted &&
                identical(_controllers[outcome.key.value], controller) &&
                identical(controller._attachmentLease, lease)) {
              await controller.detach(
                _appLocked
                    ? AcpDetachReason.authLock
                    : background.priorDetachReason ??
                          AcpDetachReason.connectionLost,
              );
            }
            return const _Done(null);
          });
        } on AcpConnectionClosedException {
          if (!_disposed) rethrow;
        } finally {
          release();
        }
      });
      handedOff = true;
      return outcome;
    } finally {
      if (!handedOff) release();
    }
  }

  /// Reads the chats saved for [hostId] while the connection to it is made, so
  /// that [showSavedChat] can show one the moment its window is known.
  ///
  /// Does nothing for a host whose chats are open here already. What no
  /// window asked for within a minute is let go.
  Future<void> loadSavedChats(int hostId) async {
    final store = _savedChats;
    if (store == null ||
        _disposed ||
        _appLocked ||
        _controllers.values.any((c) => c.state.key.hostId == hostId) ||
        _readAheadChats.values.any((r) => r.chat.key.hostId == hostId) ||
        !_readingAheadHosts.add(hostId)) {
      return;
    }
    try {
      var epoch = _savedChatEpoch;
      await for (final reopened in store.readHost(hostId)) {
        if (_disposed || _appLocked) break;
        if (epoch != _savedChatEpoch) {
          // This may be the one that was deleted while it was being read.
          epoch = _savedChatEpoch;
          continue;
        }
        final keyValue = reopened.chat.key.value;
        if (_controllers.containsKey(keyValue)) continue;
        _readAheadChats[keyValue] = reopened;
        if (_enforceGlobalTimelineMemoryBudget()) _emit();
        if (!_readAheadChats.containsKey(keyValue)) break;
      }
    } finally {
      _readingAheadHosts.remove(hostId);
    }
    if (_readAheadChats.isEmpty) return;
    _readAheadExpiry?.cancel();
    _readAheadExpiry = Timer(const Duration(minutes: 1), _readAheadChats.clear);
  }

  /// Shows the chat of a window on [hostId] as this device saved it, if
  /// [loadSavedChats] found one that [matches], and returns its state.
  ///
  /// The chat is tracked like one that lost its connection:
  /// [reconnectSession] continues it from where the copy ends.
  AcpSessionState? showSavedChat({
    required int hostId,
    required String providerId,
    required String bridgeId,
    required bool Function(String acpSessionId) matches,
  }) {
    final reopened = _readAheadChats.values.firstWhereOrNull(
      (reopened) =>
          reopened.chat.key.hostId == hostId &&
          reopened.chat.key.providerId == providerId &&
          reopened.chat.key.bridgeId == bridgeId &&
          matches(reopened.chat.key.acpSessionId),
    );
    if (reopened == null ||
        _disposed ||
        _appLocked ||
        _closedWindowBridges.contains(reopened.chat.key.bridge.value) ||
        _controllers.containsKey(reopened.chat.key.value) ||
        _evaluate(reopened.chat.key.value) is! AcpConcurrencyAllowed) {
      return null;
    }
    return _trackSavedChat(reopened).publishedState;
  }

  /// Reads the copy of [key], with the [_savedChatEpoch] it is good for.
  Future<(AcpReopenedChat?, int)> _readSavedChat(AcpSessionKey key) async {
    while (true) {
      final epoch = _savedChatEpoch;
      final saved =
          _readAheadChats[key.value] ??
          (_appLocked ? null : await _savedChats?.read(key));
      if (epoch == _savedChatEpoch) return (saved, epoch);
    }
  }

  _SessionController _trackSavedChat(AcpReopenedChat reopened) {
    final key = reopened.chat.key;
    _readAheadChats.remove(key.value);
    final controller = _SessionController.fromSavedChat(
      reopened,
      manager: this,
      clock: _clock,
      diagnostics: _diagnostics,
      detachedTurnPollInterval: _detachedTurnPollInterval,
    );
    _controllers[key.value] = controller;
    _diagnostics.info(
      'acp.manager',
      'saved_chat_shown',
      fields: {'hostId': key.hostId},
    );
    _emit();
    return controller;
  }

  /// Raised when a saved chat that is being read may no longer be shown: one
  /// was deleted, or the app was locked.
  var _savedChatEpoch = 0;

  /// Deletes what this device saved of the conversation in [key].
  void _forgetSavedChat(AcpSessionKey key) {
    final store = _savedChats;
    if (store == null || key.acpSessionId.isEmpty) return;
    _savedChatEpoch++;
    _readAheadChats.removeWhere(
      (_, reopened) =>
          reopened.chat.key.hostId == key.hostId &&
          reopened.chat.key.providerId == key.providerId &&
          reopened.chat.key.acpSessionId == key.acpSessionId,
    );
    _recoveryPredecessors.remove(key);
    unawaited(store.forget(key));
  }

  /// Deletes what this device saved of the chats on [hostId], a host that is
  /// being deleted, and saves no more of them.
  Future<void> forgetHost(int hostId) async {
    _savedChatEpoch++;
    _readAheadChats.removeWhere(
      (_, reopened) => reopened.chat.key.hostId == hostId,
    );
    _recoveryPredecessors.removeWhere((key, _) => key.hostId == hostId);
    await _savedChats?.forgetHost(hostId);
  }

  /// Nudges a live session currently in [AcpConnectionStatus.reconnecting] to
  /// retry transport recovery immediately (or reconciles its state when the
  /// underlying transport already completed its handshake).
  ///
  /// When [resetAttempts] is `true` (an explicit user retry), the backoff
  /// counter resets and any stalled open/handshake attempt is replaced.
  /// Returns `true` when the session was reconciled or an immediate retry was
  /// started.
  bool retryReconnect(AcpSessionKey key, {bool resetAttempts = false}) {
    if (_disposed || _appLocked) return false;
    final controller = _controllerFor(key);
    if (controller == null) return false;
    return controller.retryReconnect(resetAttempts: resetAttempts);
  }

  /// Loads the messages that a long chat left on the host when it opened.
  ///
  /// The agent sends the whole conversation again, once it has no turn to work
  /// on, and takes no prompt until then. Returns whether there was anything to
  /// ask for.
  bool loadEarlierMessages(AcpSessionKey key) {
    if (_disposed || _appLocked) return false;
    return _controllerFor(key)?.loadEarlierMessages() ?? false;
  }

  /// Whether [requestHistory] brings any part of the conversation of [key].
  ///
  /// The bridge itself has it and sends it in pages, which goes on beside the
  /// agent's work. A bridge that an older helper started cannot, until its
  /// agent restarts; then there is only [loadEarlierMessages].
  bool pagesHistory(AcpSessionKey key) =>
      !_disposed && !_appLocked && (_controllerFor(key)?.pagesHistory ?? false);

  /// Asks the host for the list of prompts of [key] or for a page of its
  /// conversation, and completes with the body of the answer, which
  /// `acp_history_pages.dart` reads.
  Future<String> requestHistory(AcpSessionKey key, AcpJsonMap request) {
    final controller = _controllerFor(key);
    if (!pagesHistory(key) || controller == null) {
      return Future.error(const AcpConnectionClosedException());
    }
    return controller.requestHistory(request);
  }

  /// Gets the pictures that the host left out of [page], a page of the
  /// conversation of [key].
  void loadPagePictures(AcpSessionKey key, AcpTimeline page) =>
      _controllerFor(key)?._latePictures.addPage(page);

  /// Body of [reconnectSession]. A [background] preload is one that does not
  /// select its session.
  Future<AcpSessionLaunchResult> _reconnectSession({
    required AcpWindowOrigin? origin,
    required bool restoredWindow,
    required int hostId,
    required String providerId,
    required String bridgeId,
    required String acpSessionId,
    required String cwd,
    required MonkeyMuxInstallConfirmation? confirmInstall,
    required AcpAuthenticationChooser? chooseAuthentication,
    required AcpLaunchCommand? launchCommandOverride,
    required String? providerLabelOverride,
    required AcpPermissionPolicy? permissionPolicy,
    required bool selectOnSuccess,
    required MonkeyMuxAcpBridgeMetadata? knownRemoteBridge,
    required List<AcpSessionKey> replace,
    required AcpSessionWorkspaceOptions? workspace,
    required bool takeOver,
    required ValueChanged<AcpSessionKey>? onSessionPublished,
    required _BackgroundAttach? background,
    required bool Function()? stillWanted,
    bool preserveHostYoloPermissions = false,
  }) async {
    if (_disposed) throw const AcpConnectionClosedException();
    if (selectOnSuccess) _telemetry.featureOpened();
    final key = AcpSessionKey.of(
      hostId: hostId,
      providerId: providerId,
      bridgeId: bridgeId,
      acpSessionId: acpSessionId,
    );
    // Only a new request made after a close can reopen it from Recents.
    // Adoption may itself be interrupted by a close, leaving no controller.
    final closedAtStart = isClosingMuxWindow(key.bridge);
    if (_bridgeAdoptions[key.value] case final adoption?) {
      await adoption;
      if (_disposed) throw const AcpConnectionClosedException();
    }
    // A cold app can discover a restored process before it has a controller
    // for the lock handler to detach. Guard both lookup and history loading.
    final snapshot = _controllers[key.value];
    var recoveredWindow =
        restoredWindow ||
        (snapshot != null && snapshot.attachment.bridgeKey != key.bridge);
    final reopening = snapshot == null && closedAtStart;
    // A provider can return a running bridge from another workspace on
    // this host. Only a confirmed native window may claim that bridge.
    bool wrongWorkspace() =>
        origin != null &&
        origin.projectIdentity != null &&
        origin.backend == RemoteMuxBackend.monkeyMux &&
        !_canBindWindow(origin, key);
    // Match a reopened project without relying on a now-removed connection.
    // Mux terminals follow the attached workspace after a switch. Shells
    // keep their saved folder identity. A running project bridge must still
    // pass wrongWorkspace() before we attach or change its controller.
    bool canRebind(AcpWindowOrigin? previous) {
      if (origin == null || !_originCurrent(origin)) return false;
      if (_canBindWindow(origin, key)) return true;
      if (previous?.projectIdentity == null) return true;
      if (origin.projectIdentity == null) return false;
      if (origin.backend == RemoteMuxBackend.monkeyMux &&
          previous!.backend == RemoteMuxBackend.monkeyMux) {
        return origin.workspace != null &&
            origin.workspace == previous.workspace;
      }
      return origin.projectIdentity == previous!.projectIdentity;
    }

    AcpSessionLaunchFailed wrongWorkspaceFailure() => AcpSessionLaunchFailed(
      key,
      const AcpSessionError(
        kind: AcpSessionErrorKind.bridgeUnavailable,
        message: 'Open this chat from its own MonkeyMux workspace.',
      ),
    );
    bool cancelled() =>
        !_originCurrent(origin) ||
        (selectOnSuccess && !reopening && isClosingMuxWindow(key.bridge)) ||
        (recoveredWindow && _appLocked) ||
        ((background?.userInitiated == true ||
                (selectOnSuccess && stillWanted != null)) &&
            (_appLocked || !(stillWanted?.call() ?? true)));
    if (cancelled()) {
      return AcpSessionLaunchFailed(key, acpBackgroundReconnectDeferred);
    }
    // The caller looked the bridge up before this call: once anything has
    // touched the bridge since, that answer is stale.
    final callerEpoch = _bridgeEpoch(key.bridge);
    final bridgeWasBusy = _hasBridgeWork({key.bridge.value});
    if (snapshot != null && snapshot.state.isLive) {
      // Already attached, or still opening: nothing to resolve.
      return _runOnBridges([key.bridge], () async {
        if (cancelled()) {
          return _Done(
            AcpSessionLaunchFailed(key, acpBackgroundReconnectDeferred),
          );
        }
        final existing = _controllers[key.value];
        if (existing != null && existing.state.isLive) {
          if (wrongWorkspace()) return _Done(wrongWorkspaceFailure());
          if (canRebind(existing._origin)) existing._origin = origin;
          if (selectOnSuccess) _select(key.value);
          return _Done(AcpSessionLaunchStarted(key));
        }
        return _Continue(
          _reconnectSession(
            origin: origin,
            restoredWindow: recoveredWindow,
            hostId: hostId,
            providerId: providerId,
            bridgeId: bridgeId,
            acpSessionId: acpSessionId,
            cwd: cwd,
            confirmInstall: confirmInstall,
            chooseAuthentication: chooseAuthentication,
            launchCommandOverride: launchCommandOverride,
            providerLabelOverride: providerLabelOverride,
            permissionPolicy: permissionPolicy,
            selectOnSuccess: selectOnSuccess,
            knownRemoteBridge: knownRemoteBridge,
            replace: replace,
            workspace: workspace,
            takeOver: takeOver,
            onSessionPublished: onSessionPublished,
            background: background,
            stillWanted: stillWanted,
          ),
        );
      });
    }

    // Whoever takes the input over opens the chat afresh.
    final savedRead = snapshot == null && !takeOver
        ? _readSavedChat(key)
        : null;

    // Resolving and looking up the bridge change nothing here, so they
    // happen outside the queue.
    // A saved transcript can be tracked without a connection. If the bridge
    // expired, recreate it on the requested connection. A running bridge
    // still has to pass the ownership check after lookup.
    final priorOrigin = snapshot?._origin;
    final reconnectOrigin = priorOrigin == null || canRebind(priorOrigin)
        ? origin
        : priorOrigin;
    final launch = await _resolveLaunch(
      providerId,
      origin: reconnectOrigin,
      launchCommandOverride: launchCommandOverride,
    );
    // Attaching to a custom agent's running bridge starts no process, so it
    // needs no approval: an edited or deleted definition must not strand its
    // live sessions. The launch error applies only if a process must start.
    final isBuiltin = isAcpAppDefinedProviderId(providerId);
    if (launch is _LaunchError &&
        (isBuiltin || launchCommandOverride != null)) {
      return AcpSessionLaunchFailed(key, launch.error);
    }
    final deferredLaunchError = launch is _LaunchError ? launch.error : null;
    final resolvedLaunch = launch is _ResolvedLaunch
        ? _withProviderLabel(launch, providerLabelOverride)
        : _ResolvedLaunch(
            origin: reconnectOrigin,
            providerId: providerId,
            label:
                providerLabelOverride ??
                snapshot?._providerLabel ??
                'Coding agent',
            argv: const <String>[],
          );
    final workingDirectory = await _resolveWorkingDirectory(
      hostId,
      cwd,
      trustAbsolute: true,
    );
    if (workingDirectory.error case final error?) {
      return AcpSessionLaunchFailed(key, error);
    }
    final resolvedCwd = workingDirectory.value!;
    final resolvedWorkspace = await _resolveWorkspace(
      hostId,
      cwd: resolvedCwd,
      options:
          workspace ??
          (snapshot?._savedChat == null
              ? snapshot?._workspace.options
              : null) ??
          await _recentWorkspaceFor(key),
      trustAbsolute: true,
    );
    if (resolvedWorkspace.error case final error?) {
      return AcpSessionLaunchFailed(key, error);
    }
    final reconnectWorkspace = resolvedWorkspace.value!;

    // Look the bridge up once work already running on it has ended, and
    // decide again if anything touches it before this gets a turn.
    // Sampled only while nothing runs on the bridge: work that started
    // after the wait, such as a stop, would otherwise pass for its state.
    while (_hasBridgeWork({key.bridge.value})) {
      await _awaitBridgeWork({key.bridge.value});
    }
    final epoch = _bridgeEpoch(key.bridge);
    final trustsKnownBridge = !bridgeWasBusy && epoch == callerEpoch;
    MonkeyMuxAcpBridgeMetadata? remoteBridge;
    AcpSessionLaunchFailed? lookupFailure;
    if (trustsKnownBridge && knownRemoteBridge?.id == bridgeId) {
      remoteBridge = knownRemoteBridge;
    } else {
      try {
        final remoteBridges = await _connector.listBridges(
          hostId,
          confirmInstall: confirmInstall,
        );
        remoteBridge = remoteBridges.firstWhereOrNull(
          (bridge) => bridge.id == bridgeId,
        );
      } on Object catch (error) {
        lookupFailure = AcpSessionLaunchFailed(key, _mapBridgeError(error));
      }
    }

    // Opening Recents can join a helper-restored adapter through the
    // session claim before this device has seen its workspace snapshot.
    final recoveryBridge =
        remoteBridge != null &&
            remoteBridge.providerId == providerId &&
            remoteBridge.reportsSession(acpSessionId) &&
            ((remoteBridge.recoveryPending && remoteBridge.sessionId == null) ||
                (providerId == AcpBuiltinProviderIds.antigravity &&
                    remoteBridge.recoveryMode != null &&
                    remoteBridge.sessionId == acpSessionId &&
                    remoteBridge.clientCount == 0))
        ? remoteBridge
        : null;
    if (recoveryBridge != null) recoveredWindow = true;

    final foregroundCancelled =
        selectOnSuccess && (stillWanted != null || recoveredWindow)
        ? cancelled
        : null;

    bool bridgeCanResume() {
      final bridge = remoteBridge;
      return bridge != null &&
          (background?.userInitiated != true ||
              (bridge.providerId == providerId &&
                  bridge.state == MonkeyMuxAcpProviderState.running)) &&
          bridge.state != MonkeyMuxAcpProviderState.exited &&
          bridge.state != MonkeyMuxAcpProviderState.stopped &&
          bridge.state != MonkeyMuxAcpProviderState.protocolError;
    }

    const bridgeExpired = AcpSessionError(
      kind: AcpSessionErrorKind.bridgeExpired,
      message: 'The remote native agent window is no longer available.',
    );

    if (background?.userInitiated == true) {
      if (_appLocked || !(stillWanted?.call() ?? true)) {
        return AcpSessionLaunchFailed(key, acpBackgroundReconnectDeferred);
      }
      if (lookupFailure != null) return lookupFailure;
      if (!bridgeCanResume()) return AcpSessionLaunchFailed(key, bridgeExpired);
    }

    if (deferredLaunchError != null) {
      // This custom agent cannot start a new process, so its bridge must
      // still be running. Find out before ending the sessions in [replace].
      if (lookupFailure != null) return lookupFailure;
      if (!bridgeCanResume()) {
        return AcpSessionLaunchFailed(
          key,
          selectOnSuccess ? deferredLaunchError : bridgeExpired,
        );
      }
    }

    if (cancelled()) {
      return AcpSessionLaunchFailed(key, acpBackgroundReconnectDeferred);
    }
    if (replace.isNotEmpty && lookupFailure != null) return lookupFailure;
    if (bridgeCanResume() && wrongWorkspace()) return wrongWorkspaceFailure();
    if (!bridgeCanResume() && origin != null && reconnectOrigin != origin) {
      return wrongWorkspaceFailure();
    }
    // An expired bridge can also resolve to an agent already running under
    // another bridge ID. Do not stop the chosen chats until we know which.
    final pendingStops = !bridgeCanResume() && resolvedLaunch.isProjectWorkspace
        ? replace
        : const <AcpSessionKey>[];
    try {
      if (pendingStops.isEmpty) {
        await _stopSessions(
          replace,
          launchOrigin: reconnectOrigin,
          cancelled: () =>
              cancelled() || (bridgeCanResume() && wrongWorkspace()),
        );
      }
    } on Object catch (error) {
      return AcpSessionLaunchFailed(key, _mapBridgeError(error));
    }
    final read = await savedRead ?? (null, _savedChatEpoch);
    final (saved, savedEpoch) = read.$2 == _savedChatEpoch
        ? read
        : await _readSavedChat(key);
    final predecessor =
        saved == null && snapshot == null && !takeOver && recoveryBridge != null
        ? await _readRecoveryPredecessor(key)
        : null;

    final bridges = [
      key.bridge,
      for (final candidate in pendingStops) candidate.bridge,
    ];
    return _runOnBridges(bridges, () async {
      if (cancelled()) {
        return _Done(
          AcpSessionLaunchFailed(key, acpBackgroundReconnectDeferred),
        );
      }
      // Another operation may have opened or closed it meanwhile.
      final tracked = _controllers[key.value];
      if ((tracked?.state.isLive == true || bridgeCanResume()) &&
          wrongWorkspace()) {
        return _Done(wrongWorkspaceFailure());
      }
      if (tracked != null && tracked.state.isLive) {
        if (canRebind(tracked._origin)) tracked._origin = origin;
        if (selectOnSuccess) _select(key.value);
        return _Done(AcpSessionLaunchStarted(key));
      }
      Future<AcpSessionLaunchResult> again() async {
        // A retry after a slot wait or stale history is still the original
        // request. A close during that wait must not count as a new open.
        if (cancelled()) {
          return AcpSessionLaunchFailed(key, acpBackgroundReconnectDeferred);
        }
        return _reconnectSession(
          origin: origin,
          restoredWindow: recoveredWindow,
          hostId: hostId,
          providerId: providerId,
          bridgeId: bridgeId,
          acpSessionId: acpSessionId,
          cwd: cwd,
          confirmInstall: confirmInstall,
          chooseAuthentication: chooseAuthentication,
          launchCommandOverride: launchCommandOverride,
          providerLabelOverride: providerLabelOverride,
          permissionPolicy: permissionPolicy,
          preserveHostYoloPermissions: preserveHostYoloPermissions,
          selectOnSuccess: selectOnSuccess,
          knownRemoteBridge: null,
          replace: pendingStops,
          workspace: workspace,
          takeOver: takeOver,
          onSessionPublished: onSessionPublished,
          background: background,
          stillWanted: stillWanted,
        );
      }

      // What was looked up about the bridge may be stale now.
      if (_bridgeEpoch(key.bridge) != epoch) return _Continue(again());

      if (background != null) {
        // Never undo a detach the user or the lock asked for, even one that
        // ran while this waited, or attach a window the user is closing.
        final reason = tracked?.state.detachReason;
        if (_closedWindowBridges.contains(key.bridge.value) ||
            (tracked?.state.status == AcpConnectionStatus.detached &&
                reason != null &&
                reason != AcpDetachReason.connectionLost &&
                !(background.userInitiated &&
                    reason == AcpDetachReason.authLock))) {
          return _Done(
            AcpSessionLaunchFailed(key, acpBackgroundReconnectCancelled),
          );
        }
        // Nothing attaches behind the app lock.
        if (_appLocked || !(stillWanted?.call() ?? true)) {
          return _Done(
            AcpSessionLaunchFailed(key, acpBackgroundReconnectDeferred),
          );
        }
      }

      final decision = _evaluate(key.value, replacing: pendingStops);
      if (_blockedByStartingLaunch(decision)) {
        return _Continue(_reservationsChanged().then((_) => again()));
      }
      if (decision is AcpConcurrencyRequiresChoice) {
        return _Done(AcpSessionLaunchBlocked(decision));
      }

      if (lookupFailure != null) return _Done(lookupFailure);
      // Recents can reopen a detached chat after its agent process expired.
      // Only restore this exact chat, and never override a caller's policy.
      final previous =
          tracked?.state ??
          (savedEpoch != _savedChatEpoch
              ? null
              : saved?.chat.key == key
              ? saved?.chat.state
              : predecessor);
      // A recovered bridge can be newer than the copy on this device.
      // Older helpers only supply the policy, so keep the exact local mode
      // when it is consistent with that policy.
      final recovery = providerId == AcpBuiltinProviderIds.antigravity
          ? recoveryBridge
          : null;
      final hostPolicy = recovery?.permissionPolicy;
      final cachedMode = _SessionController._restartModeFor(previous);
      // A helper that predates recoveryMode can still report an edit
      // grant newer than a cached Plan or Default on this device.
      final fallbackMode =
          hostPolicy == AcpPermissionPolicy.autoAcceptEdits &&
              cachedMode != 'auto'
          ? 'accept-edits'
          : cachedMode;
      final restartMode =
          providerId == AcpBuiltinProviderIds.antigravity &&
              (permissionPolicy == null ||
                  permissionPolicy == AcpPermissionPolicy.autoAcceptEdits)
          ? _SessionController._confirmedRestartMode(
              recovery?.recoveryMode ?? fallbackMode,
              hostPolicy ?? previous?.permissionPolicy,
            )
          : null;
      final restartPolicy =
          permissionPolicy ??
          switch (restartMode) {
            _
                when hostPolicy == AcpPermissionPolicy.readOnly ||
                    (providerId == AcpBuiltinProviderIds.antigravity &&
                        hostPolicy == null &&
                        previous?.permissionPolicy ==
                            AcpPermissionPolicy.readOnly) =>
              AcpPermissionPolicy.readOnly,
            null when hostPolicy == AcpPermissionPolicy.autoAcceptEdits =>
              AcpPermissionPolicy.autoAcceptEdits,
            'auto' || 'accept-edits' => AcpPermissionPolicy.autoAcceptEdits,
            _ => AcpPermissionPolicy.ask,
          };
      if (!bridgeCanResume()) {
        // Recreating this bridge holds its lifecycle queue. Never wait
        // for a stop on that same bridge inside the recreation.
        if (!selectOnSuccess ||
            pendingStops.any((candidate) => candidate.bridge == key.bridge)) {
          return _Done(AcpSessionLaunchFailed(key, bridgeExpired));
        }
        if (deferredLaunchError != null) {
          return _Done(AcpSessionLaunchFailed(key, deferredLaunchError));
        }
        // A revoked share must leave a detached transcript available even
        // if the replacement gets a different bridge ID.
        final prior = foregroundCancelled == null ? null : tracked;
        if (tracked != null && prior == null) {
          _controllers.remove(key.value);
          _emit();
        }
        _diagnostics.info(
          'acp.manager',
          'resume_bridge_recreated',
          fields: {'hostId': hostId, 'bridgeId': bridgeId},
        );
        // The new bridge and its history load run outside the queue,
        // holding this session's slot until the new one is tracked.
        final reservation = _reserveSlot();
        final pending = () async {
          if (prior == null) await tracked?.disposeLocal();
          if (cancelled()) {
            reservation.release();
            return AcpSessionLaunchFailed(key, acpBackgroundReconnectDeferred);
          }
          // The old window can close while the helper starts its replacement.
          final restarted = await _startBridgeAndSession(
            pendingStops: pendingStops,
            hostId: hostId,
            cancelled: cancelled,
            launch: resolvedLaunch,
            cwd: resolvedCwd,
            confirmInstall: confirmInstall,
            chooseAuthentication: chooseAuthentication,
            existingSessionId: acpSessionId,
            restartMode: restartMode,
            permissionPolicy: restartPolicy,
            preserveHostYoloPermissions: preserveHostYoloPermissions,
            workspace: reconnectWorkspace,
            onSessionPublished: onSessionPublished,
            reservation: reservation,
            pendingHandoffContext:
                prior?.state.pendingHandoffContext ??
                tracked?.state.pendingHandoffContext,
          );
          if (restarted is AcpSessionLaunchStarted) {
            if (prior != null &&
                restarted.key != key &&
                identical(_controllers[key.value], prior)) {
              _controllers.remove(key.value);
              _emit();
              await prior.disposeLocal(permanent: false);
            }
            await _recentSessions.remove(key);
          }
          return restarted;
        }();
        _trackBridgeWork(key.bridge, pending);
        return _Continue(pending);
      }

      final liveBridge = remoteBridge!;
      final existing =
          tracked ??
          (saved != null &&
                  savedEpoch == _savedChatEpoch &&
                  saved.chat.continuesOn(liveBridge)
              ? _trackSavedChat(saved)
              : null);
      var resolved = resolvedLaunch;
      if (deferredLaunchError != null && existing == null) {
        // Show the label the running agent was started with.
        final bridgeLabel = liveBridge.provider.trim();
        if (providerLabelOverride == null && bridgeLabel.isNotEmpty) {
          resolved = _withProviderLabel(resolvedLaunch, bridgeLabel);
        }
      }

      final heldElsewhere = existing?.isHeldElsewhere ?? false;
      final holder = liveBridge.writer;
      if (existing != null &&
          heldElsewhere &&
          !takeOver &&
          holder != null &&
          !holder.stale &&
          !holder.shared &&
          _liveAttachment(key.bridge) == null) {
        // Still held by a live device that does not share the chat: keep
        // the frozen view, with its
        // transcript and whether this device lost the chat, and refresh
        // only who holds it. When a sibling session here already took the
        // input back, this one reopens on that attachment instead.
        existing.refreshRemoteWriter(holder);
        if (selectOnSuccess) {
          _select(key.value);
        } else {
          _emit();
        }
        return _Done(AcpSessionLaunchStarted(key));
      }

      // Re-attach an existing (detached) controller in place when
      // possible. Its history load runs outside the queue.
      // A recovered window has a new process. Its old sequence numbers,
      // initialization and pending permission requests belong to the old one.
      // Even a copy already keyed to the replacement must recheck recovery
      // ownership before sending any policy or restoring the mode.
      final restored =
          existing != null &&
          (existing.attachment.bridgeKey != key.bridge || recovery != null);
      // Only what the bridge still has can be added to a saved chat. It shows
      // until the chat opened in its place is ready.
      final outdated = existing?.isOutdatedCopyFor(liveBridge) ?? false;
      if (existing != null && !heldElsewhere && !restored && !outdated) {
        final selectedBefore = _selectedKeyValue;
        background?.hold(existing, priorReason: existing.state.detachReason);
        final held = foregroundCancelled == null ? null : _holdDispatch([key]);
        // A failed session does not count until it is reattaching.
        final reservation = existing.state.isOpenMuxWindow
            ? null
            : _reserveSlot();
        _notifyPublished(onSessionPublished, key);
        // Like staying detached, a background reattach leaves recents alone
        // until the user opens the session again; one they are looking at
        // counts as open.
        if (background != null &&
            !background.adopted &&
            _selectedKeyValue != key.value) {
          existing.openedByUser = false;
        }
        var copyOutdated = false;
        final pending =
            () async {
              // Re-send this workspace on the reattached session's load/resume.
              existing.updateWorkingDirectory(resolvedCwd);
              if (existing._savedChat == null) {
                existing._useWorkspace(reconnectWorkspace);
              } else {
                existing._openFromCopyAs(
                  resolved,
                  permissionPolicy: permissionPolicy ?? AcpPermissionPolicy.ask,
                  preserveHostYoloPermissions: preserveHostYoloPermissions,
                  workspace: reconnectWorkspace,
                  workspaceChosen: workspace != null,
                );
              }
              try {
                await existing.reconnect(
                  remoteBridge: liveBridge,
                  cancelled: foregroundCancelled,
                  chooseAuthentication: chooseAuthentication,
                  background: background,
                );
              } on _OutdatedCopyException {
                copyOutdated = true;
                if (background != null && background.held.remove(existing)) {
                  _releaseDispatch([existing]);
                }
                return AcpSessionLaunchFailed(
                  key,
                  acpBackgroundReconnectCancelled,
                );
              } on AcpConnectionClosedException catch (error) {
                return AcpSessionLaunchFailed(key, _mapBridgeError(error));
              } on _LaunchException catch (error) {
                // Another device took the input while this one was detached:
                // the session stays open read-only, offering to take it back.
                if (!existing.isHeldElsewhere) {
                  _emit();
                  return AcpSessionLaunchFailed(
                    error.key ?? key,
                    error.error,
                    terminalAuthentication: error.terminalAuthentication,
                  );
                }
                // Publish the read-only state that history-replay holding
                // deferred.
                existing._commitPublishedState();
              }
              if (foregroundCancelled?.call() == true) {
                return AcpSessionLaunchFailed(
                  key,
                  acpBackgroundReconnectCancelled,
                );
              }
              if (background?.userInitiated == true &&
                  existing.state.status == AcpConnectionStatus.detached) {
                return AcpSessionLaunchFailed(
                  key,
                  acpBackgroundReconnectCancelled,
                );
              }
              if (background != null &&
                  _appLocked &&
                  !existing.isHeldElsewhere) {
                // The app locked while this reattached, perhaps before the
                // lock saw it live: it stays detached like the others.
                await existing.detach(AcpDetachReason.authLock);
                return AcpSessionLaunchFailed(
                  key,
                  acpBackgroundReconnectCancelled,
                );
              }
              if (canRebind(existing._origin)) existing._origin = origin;
              // A session selected while this one reattached stays selected.
              if (selectOnSuccess &&
                  (_selectedKeyValue == selectedBefore ||
                      _selectedKeyValue == null)) {
                _select(key.value);
              } else {
                _emit();
              }
              if (!existing.isHeldElsewhere) _resolveSetupFailure(key.value);
              if ((selectOnSuccess || (background?.adopted ?? false)) &&
                  !existing.isHeldElsewhere) {
                existing.openedByUser = true;
                await _recordRecent(existing.state);
              }
              return AcpSessionLaunchStarted(key);
            }().whenComplete(() {
              if (held != null) _releaseDispatch(held);
              reservation?.release();
            });
        _trackBridgeWork(key.bridge, pending);
        // Opening the chat afresh waits for this work, so it is no part of it.
        return _Continue(
          pending.then((result) => copyOutdated ? again() : result),
        );
      }

      // A disconnect can interrupt setup after initialize but before the
      // settings reach the adapter. Until the first successful session/load,
      // reapply the saved settings when the unclaimed adapter is opened.
      final freshAdapter = recoveryBridge != null;
      return _Continue(
        _attachAndOpen(
          hostId: hostId,
          launch: resolved,
          bridgeId: bridgeId,
          cwd: resolvedCwd,
          existingSessionId: acpSessionId,
          confirmInstall: null,
          chooseAuthentication: chooseAuthentication,
          permissionPolicy:
              freshAdapter &&
                  providerId == AcpBuiltinProviderIds.antigravity &&
                  (permissionPolicy != null ||
                      restartMode != null ||
                      hostPolicy != null)
              ? restartPolicy
              : restored
              ? existing._permissionPolicy
              : permissionPolicy ?? AcpPermissionPolicy.ask,
          preserveHostYoloPermissions: preserveHostYoloPermissions,
          workspace: reconnectWorkspace,
          workspaceChosen: workspace != null,
          liveBridge: liveBridge,
          cancelled: recoveredWindow || restored
              ? cancelled
              : foregroundCancelled,
          selectOnSuccess: selectOnSuccess,
          takeOver: takeOver,
          replacing: heldElsewhere || restored || outdated ? existing : null,
          loadStoredSession: restored || freshAdapter,
          freshHelperAdapter: freshAdapter,
          restartMode: freshAdapter ? restartMode : null,
          restoredWindow: recoveredWindow,
          onSessionPublished: onSessionPublished,
          background: background,
        ),
      );
    });
  }

  /// Refreshes who holds [key]'s input while this device shows it read-only.
  ///
  /// Best effort: without an SSH session, or once the session is no longer
  /// held elsewhere, nothing changes.
  Future<void> refreshHeldSession(AcpSessionKey key) async {
    final controller = _controllers[key.value];
    // A sibling session here may already hold the input; reopening this one
    // joins it, so there is no other holder to report.
    if (controller == null ||
        !controller.isHeldElsewhere ||
        _liveAttachment(key.bridge) != null) {
      return;
    }
    final MonkeyMuxAcpBridgeMetadata status;
    try {
      status = await _connector.bridgeStatus(key.hostId, key.bridgeId);
    } on Object {
      return;
    }
    final holder = status.writer;
    if (holder == null ||
        holder.stale ||
        !identical(_controllers[key.value], controller) ||
        !controller.isHeldElsewhere) {
      return;
    }
    controller.refreshRemoteWriter(holder);
  }

  /// Lists safe metadata for remote bridges on [hostId].
  Future<List<MonkeyMuxAcpBridgeMetadata>> listRemoteBridges(int hostId) =>
      _connector.listBridges(hostId);

  /// Loads the configured MCP servers offered when launching a session.
  ///
  /// Returns an empty list when none are configured or storage is
  /// unavailable; launching never depends on this succeeding.
  Future<List<AcpMcpServerConfig>> loadMcpServers() async {
    final service = _mcpServerService;
    if (service == null) return const <AcpMcpServerConfig>[];
    try {
      return await service.listServers();
    } on Object catch (error) {
      _diagnostics.warning(
        'acp.manager',
        'mcp_servers_load_failed',
        fields: {'errorType': error.runtimeType},
      );
      return const <AcpMcpServerConfig>[];
    }
  }

  /// Selects [key] as the active session and persists it as last-selected.
  Future<void> selectSession(AcpSessionKey key) async {
    if (!_controllers.containsKey(key.value)) return;
    _select(key.value);
    // A new session still being set up has no id to come back to.
    if (key.acpSessionId.isEmpty) return;
    await _adoptBackgroundReconnect(key);
    await _recentSessions.setLastSelected(key);
  }

  /// Refreshes [key]'s last-viewed timestamp for cross-session timeline memory
  /// eviction ordering.
  void markSessionViewed(AcpSessionKey key) {
    _controllerFor(key)?.markViewed();
  }

  /// Approximate timeline bytes currently retained by detached/offscreen
  /// session controllers.
  @visibleForTesting
  int get debugDetachedTimelineBytes {
    var total = 0;
    for (final controller in _controllers.values) {
      if (controller._isDetachedForMemoryBudget(
        selectedKeyValue: _selectedKeyValue,
      )) {
        total += controller.estimatedTimelineBytes;
      }
    }
    return total;
  }

  /// Treats [key]'s window as opened by the user: a background attach of it
  /// loads at full speed from now on, and its session enters recents, now if
  /// it is ready and otherwise once it is.
  void adoptBackgroundReconnect(AcpSessionKey key) =>
      unawaited(_adoptBackgroundReconnect(key));

  Future<void> _adoptBackgroundReconnect(AcpSessionKey key) async {
    for (final attach in _backgroundAttaches) {
      if (attach.bridge == key.bridge &&
          (!attach.userInitiated || attach.sessionId == key.acpSessionId)) {
        attach.adopt();
      }
    }
    final controller = _controllerFor(key);
    if (controller == null ||
        controller.openedByUser ||
        controller.state.status != AcpConnectionStatus.ready ||
        controller.isHeldElsewhere) {
      return;
    }
    controller.openedByUser = true;
    await _recordRecent(controller.state);
  }

  /// Tells the manager whether the app is locked.
  ///
  /// While it is, no background reconnect attaches. One loading history when
  /// the lock comes finishes at full speed, and if the app is still locked
  /// then, detaches its session for the lock, since the lock's own detaches
  /// cover only sessions that were live. A lock detach that waited for a load
  /// and runs once the app is unlocked again does nothing: the user can see
  /// that session now.
  void setAppLocked({required bool locked}) {
    _appLocked = locked;
    if (!locked) return;
    _savedChatEpoch++;
    _readAheadChats.clear();
    for (final chat in _sideChats.toList()) {
      unawaited(chat.close());
    }
    for (final attach in _backgroundAttaches) {
      attach.hurry();
    }
  }

  /// Why the setup of the session a chat showed under [key] failed, if it
  /// did and has not been retried.
  AcpSetupFailure? setupFailure(AcpSessionKey key) =>
      _setupFailures[key.value]?.failure;

  /// Starts the session whose setup failed under [key] again, on a fresh
  /// bridge with the same agent command, folder and workspace.
  ///
  /// Behaves like [startNewSession] (or [resumeProviderSession] for a stored
  /// session), including [onSessionPublished] and the concurrency limit.
  /// Without a recorded failure for [key], fails without starting anything.
  Future<AcpSessionLaunchResult> retrySetup(
    AcpSessionKey key, {
    AcpAuthenticationChooser? chooseAuthentication,
    List<AcpSessionKey> replace = const <AcpSessionKey>[],
    ValueChanged<AcpSessionKey>? onSessionPublished,
  }) async {
    if (_disposed) throw const AcpConnectionClosedException();
    final failed = _setupFailures[key.value];
    // A second tap while a retry runs starts nothing.
    if (failed == null || failed.retrying) {
      return AcpSessionLaunchFailed(key, _untrackedSessionError);
    }
    failed.retrying = true;
    // The record stays until the new start is tracked: a retry that fails
    // before then can be tried again.
    try {
      final result = await failed.restart(
        chooseAuthentication: chooseAuthentication,
        replace: replace,
        onSessionPublished: (next) {
          _resolveSetupFailure(key.value);
          _rekey(key, next);
          _notifyPublished(onSessionPublished, next);
        },
      );
      // A start that was never published, such as reattaching a session
      // still running, ends the failure too.
      if (result is AcpSessionLaunchStarted) _resolveSetupFailure(key.value);
      return result;
    } finally {
      failed.retrying = false;
    }
  }

  /// The session shown under [from] continues under [to]. Prompts handed
  /// back under [from] move with it, and [sessionRekeys] reports it, so its
  /// draft follows even when no chat shows it.
  void _rekey(AcpSessionKey from, AcpSessionKey to) {
    if (_disposed || from == to) return;
    if (_returnedPrompts.containsKey(from.value)) {
      moveReturnedPrompts(from, to);
      _returnedPromptsRevision.value++;
    }
    _rekeys.add((from: from, to: to));
  }

  /// The session whose setup failed under [failedKeyValue] has a session
  /// again: the failure is gone.
  void _resolveSetupFailure(String failedKeyValue) =>
      _setupFailures.remove(failedKeyValue);

  /// Changes when prompts are handed back for [takeReturnedPrompts].
  ValueListenable<int> get returnedPromptsRevision => _returnedPromptsRevision;

  /// Prompts queued while the session under [key] was being set up, whose
  /// setup then failed. None of them reached the agent; its chat puts them
  /// back in the composer. Each is returned once.
  List<List<AcpContentBlock>> takeReturnedPrompts(AcpSessionKey key) => [
    for (final returned
        in _returnedPrompts.remove(key.value) ?? const <_ReturnedPrompt>[])
      if (!returned.taken) (returned..taken = true).content,
  ];

  /// Gives back prompts a chat took but could not put in its composer yet.
  void restoreReturnedPrompts(
    AcpSessionKey key,
    List<List<AcpContentBlock>> prompts,
  ) {
    if (prompts.isEmpty || _disposed) return;
    _returnedPrompts.putIfAbsent(key.value, () => []).insertAll(0, [
      for (final content in prompts) _ReturnedPrompt(content),
    ]);
  }

  /// Keeps prompts handed back under [from] for the chat that now shows the
  /// session under [to].
  void moveReturnedPrompts(AcpSessionKey from, AcpSessionKey to) {
    final moved = _returnedPrompts.remove(from.value);
    if (moved == null || from == to) {
      if (moved != null) _returnedPrompts[from.value] = moved;
      return;
    }
    _returnedPrompts.putIfAbsent(to.value, () => []).insertAll(0, moved);
  }

  /// Sends a prompt turn on [key], snapshotting [content] atomically.
  ///
  /// When the prompt is accepted into the local queue, [onQueued] is invoked
  /// synchronously with its local message identifier before dispatch begins.
  Future<AcpPromptResult> prompt(
    AcpSessionKey key,
    List<AcpContentBlock> content, {
    void Function(String localMessageId)? onQueued,
  }) {
    _reportAttachmentTelemetry(content);
    final controller = _requireController(key);
    return controller.prompt(content, onQueued: onQueued);
  }

  /// Discards any pending handoff context waiting to accompany the next prompt
  /// on [key].
  void clearPendingHandoffContext(AcpSessionKey key) {
    _controllerFor(key)?.clearPendingHandoffContext();
  }

  /// Reports coarse, allowlisted attachment counts for one prompt turn.
  ///
  /// Only category and count are reported; content, file names, and paths
  /// are never inspected beyond determining the ACP content-block type.
  void _reportAttachmentTelemetry(List<AcpContentBlock> content) {
    final counts = <String, int>{};
    for (final block in content) {
      final category = switch (block) {
        AcpImageContent() => 'image',
        AcpAudioContent() => 'audio',
        AcpResourceContent() || AcpResourceLinkContent() => 'resource',
        AcpTextContent() || AcpUnknownContent() => null,
      };
      if (category == null) continue;
      counts[category] = (counts[category] ?? 0) + 1;
    }
    counts.forEach(
      (category, count) =>
          _telemetry.attachmentSent(category: category, count: count),
    );
  }

  /// Offers a queued prompt to the running turn. A stale tap or a turn that
  /// has already moved on from [expectedTurnToken] has no outcome.
  Future<AcpSteeringOutcome?> steerQueuedPrompt(
    AcpSessionKey key,
    String localMessageId, {
    int? expectedTurnToken,
  }) async => _controllerFor(key)
      ?.steerQueuedPrompt(localMessageId, expectedTurnToken: expectedTurnToken);

  /// Cancels one queued prompt before it reaches the agent.
  ///
  /// Returns `true` if the prompt was still queued and was removed, or `false`
  /// when it had already been dispatched, was steering, or was no longer found.
  bool cancelQueuedPrompt(AcpSessionKey key, String localMessageId) =>
      _controllerFor(key)?.cancelQueuedPrompt(localMessageId) ?? false;

  /// Marks [localMessageId] as being edited so it will not dispatch until
  /// [replaceQueuedPrompt], [endEditingQueuedPrompt], or [cancelQueuedPrompt]
  /// finishes. Returns the prompt's queued content blocks while it is still
  /// queued and not steering, or `null` otherwise.
  List<AcpContentBlock>? beginEditingQueuedPrompt(
    AcpSessionKey key,
    String localMessageId,
  ) => _controllerFor(key)?.beginEditingQueuedPrompt(localMessageId);

  /// Releases the edit hold on [localMessageId] without changing its content,
  /// resuming queue dispatch if the session is idle.
  void endEditingQueuedPrompt(AcpSessionKey key, String localMessageId) =>
      _controllerFor(key)?.endEditingQueuedPrompt(localMessageId);

  /// Replaces the content of a queued prompt in-place, preserving its queue
  /// position and resuming dispatch when the session is idle.
  ///
  /// Returns `true` if replaced, or `false` when the prompt is no longer
  /// queued or is currently steering. Throws [AcpPromptQueueFullException] if
  /// the replacement exceeds the session's queued byte budget.
  bool replaceQueuedPrompt(
    AcpSessionKey key,
    String localMessageId,
    List<AcpContentBlock> content,
  ) =>
      _controllerFor(key)?.replaceQueuedPrompt(localMessageId, content) ??
      false;

  /// Cancels the active prompt turn for [key].
  Future<void> cancelPrompt(AcpSessionKey key) =>
      _requireController(key).cancelPrompt();

  /// Cancels one running tool call advertising `capabilities.cancel` (ACP v2).
  Future<void> cancelToolCall(AcpSessionKey key, String toolCallId) =>
      _requireController(key).cancelToolCall(toolCallId);

  /// Cancels one running display terminal advertising `capabilities.cancel`
  /// (ACP v2).
  Future<void> cancelTerminal(AcpSessionKey key, String terminalId) =>
      _requireController(key).cancelTerminal(terminalId);

  /// Stops the current work of [key]'s subagent [childSessionId], when that
  /// child is working and advertises `cancel`. Its parents keep running.
  Future<void> cancelSubagent(AcpSessionKey key, String childSessionId) =>
      _requireController(key).cancelSubagent(childSessionId);

  /// Sets a generic session configuration option.
  Future<void> setConfigOption(
    AcpSessionKey key, {
    required String configId,
    required Object value,
  }) {
    final controller = _requireController(key);
    Future<void> apply() =>
        controller.setConfigOption(configId: configId, value: value);
    return configId == 'mode' ? controller._changePermissions(apply) : apply();
  }

  /// Changes MonkeySSH's local permission policy (`ask`, `autoAcceptEdits`,
  /// or `yolo`) for one live session.
  Future<void> setPermissionPolicy(
    AcpSessionKey key,
    AcpPermissionPolicy policy,
  ) {
    final controller = _requireController(key);
    return controller._changePermissions(
      () => controller.setPermissionPolicy(policy),
    );
  }

  /// Changes MonkeySSH's Ask/YOLO behavior for one live session.
  Future<void> setAutoApprovePermissions(
    AcpSessionKey key, {
    required bool enabled,
  }) => setPermissionPolicy(
    key,
    enabled ? AcpPermissionPolicy.yolo : AcpPermissionPolicy.ask,
  );

  /// Returns the MCP-over-ACP bridge bound to [key]'s attachment, if any.
  AcpMcpOverAcpBridge? mcpBridgeFor(AcpSessionKey key) =>
      _controllerFor(key)?.attachment.capabilityService?.mcpBridge;

  /// Sets the legacy session mode.
  Future<void> setMode(AcpSessionKey key, String modeId) {
    final controller = _requireController(key);
    return controller._changePermissions(() => controller.setMode(modeId));
  }

  /// Sets the legacy session model.
  Future<void> setModel(AcpSessionKey key, String modelId) =>
      _requireController(key).setModel(modelId);

  /// Answers a pending permission request with [optionId].
  Future<void> respondToPermission(
    AcpSessionKey key,
    String requestKey,
    String optionId,
  ) => _requireController(key).respondToPermission(requestKey, optionId);

  /// Cancels a pending permission request.
  Future<void> cancelPermission(AcpSessionKey key, String requestKey) =>
      _requireController(key).cancelPermission(requestKey);

  /// Current working directory of a child, including inherited parent patches.
  String? childWorkingDirectory(AcpSessionKey key, String child) {
    final controller = _controllerFor(key);
    if (controller == null) return null;
    // A key from the session's setup has no id; the session has one now.
    final root = controller.state.key.acpSessionId;
    var id = child;
    while (id != root) {
      final parent = controller._childParents[id];
      if (parent == null) return null;
      if (controller._childCwds[id] case final cwd?) return cwd;
      id = parent;
    }
    return controller.state.cwd;
  }

  /// Signals changes to the live terminal list on this session's attachment.
  Listenable? terminalActivity(AcpSessionKey key) =>
      _controllerFor(key)?.attachment.capabilityService?.terminalActivity;

  /// Only terminals owned by this conversation or an admitted descendant.
  Iterable<AcpRunningTerminal> runningTerminals(AcpSessionKey key) {
    final controller = _controllerFor(key);
    final terminals =
        controller?.attachment.capabilityService?.runningTerminals;
    if (controller == null || terminals == null) return const [];
    return terminals.where(
      (terminal) => controller._ownsSession(terminal.sessionId),
    );
  }

  /// Live output of terminal [terminalId] that [key]'s agent runs through
  /// this client, for tool calls that embed it.
  ///
  /// The value stays `null` for terminals this client does not know, such as
  /// ones from a previous app run replayed by `session/load`.
  ValueListenable<AcpTerminalDisplay?> terminalDisplay(
    AcpSessionKey key,
    String terminalId, {
    String? childSessionId,
  }) {
    final controller = _controllerFor(key);
    if (childSessionId != null &&
        controller?._childParents.containsKey(childSessionId) != true) {
      return _unknownTerminalDisplay;
    }
    final service = controller?.attachment.capabilityService;
    if (controller == null || service == null) return _unknownTerminalDisplay;
    // Under the session's current id: a key from its setup has none.
    return service.terminalDisplay(
      childSessionId ?? controller.state.key.acpSessionId,
      terminalId,
    );
  }

  /// Dismisses the notice the user saw, revealing the next queued notice if
  /// any, without disturbing notices that arrived during the tap.
  void dismissNotice(AcpSessionKey key, AcpNoticeUpdate notice) {
    final controller = _controllerFor(key);
    if (controller == null) return;
    final current = controller.state.notices;
    final index = current.indexWhere((item) => identical(item, notice));
    if (index < 0) return;
    if (identical(controller._activeRetryNotice, notice)) {
      controller._activeRetryNotice = null;
    }
    final remaining = List<AcpNoticeUpdate>.of(current)..removeAt(index);
    controller._update((s) => s.copyWith(notices: remaining));
  }

  /// Returns a pending write body for explicit in-memory review only.
  String? pendingWriteContent(AcpSessionKey key, String requestKey) =>
      _requireController(key).pendingWriteContent(requestKey);

  /// Approves a pending file write after explicit user confirmation.
  Future<void> approveWrite(AcpSessionKey key, String requestKey) =>
      _requireController(key).approveWrite(requestKey);

  /// Rejects a pending file write.
  Future<void> rejectWrite(AcpSessionKey key, String requestKey) =>
      _requireController(key).rejectWrite(requestKey);

  /// Accepts a pending elicitation: a validated form [content], or consent to
  /// open a URL-mode link (no content). Open the URL only after this returns.
  Future<void> acceptElicitation(
    AcpSessionKey key,
    String requestKey, {
    Map<String, Object?>? content,
  }) => _requireController(key).acceptElicitation(requestKey, content);

  /// Declines a pending elicitation.
  Future<void> declineElicitation(AcpSessionKey key, String requestKey) =>
      _requireController(key).declineElicitation(requestKey);

  /// Cancels a pending elicitation the user dismissed without choosing.
  Future<void> cancelElicitation(AcpSessionKey key, String requestKey) =>
      _requireController(key).cancelElicitation(requestKey);

  /// Stops showing that a URL elicitation is being finished in a browser.
  void dismissAwaitingElicitation(AcpSessionKey key, String elicitationId) =>
      _requireController(key).dismissAwaitingElicitation(elicitationId);

  /// Reads and decodes a `ui://` resource from [serverId] through [key]'s
  /// active MonkeyMux bridge (`monkeyssh/mcp_ui/resources_read`).
  Future<McpUiResourcePayload> readMcpUiResource(
    AcpSessionKey key, {
    required String serverId,
    required String uri,
    Duration? timeout,
  }) =>
      _requireController(key)
          .readMcpUiResource(serverId: serverId, uri: uri, timeout: timeout);

  /// Reads a raw MCP `ReadResourceResult` object for a `ui://` resource from
  /// [serverId] through [key]'s active MonkeyMux bridge.
  Future<AcpJsonMap> readMcpUiResourceRaw(
    AcpSessionKey key, {
    required String serverId,
    required String uri,
    Duration? timeout,
  }) =>
      _requireController(key)
          .readMcpUiResourceRaw(serverId: serverId, uri: uri, timeout: timeout);

  /// Invokes an MCP tool on [serverId] through [key]'s active MonkeyMux bridge
  /// (`monkeyssh/mcp_ui/tools_call`), returning the raw `CallToolResult`.
  Future<Map<String, Object?>> callMcpUiTool(
    AcpSessionKey key, {
    required String serverId,
    required String name,
    Map<String, Object?>? arguments,
    Duration? timeout,
  }) => _requireController(key).callMcpUiTool(
    serverId: serverId,
    name: name,
    arguments: arguments,
    timeout: timeout,
  );

  /// Stores or replaces bounded per-app model context for [appId] on [key].
  ///
  /// Passing an empty [blocks] list removes [appId]'s stored context.
  void updateMcpUiModelContext(
    AcpSessionKey key,
    String appId,
    List<AcpContentBlock> blocks, {
    String? title,
  }) {
    final controller = _controllerFor(key);
    if (controller == null) return;
    controller.updateMcpUiModelContext(appId, blocks, title: title);
  }

  /// Clears stored MCP UI model context for [appId] (or all apps when [appId]
  /// is omitted) on [key].
  void clearMcpUiModelContext(AcpSessionKey key, [String? appId]) {
    final controller = _controllerFor(key);
    if (controller == null) return;
    controller.clearMcpUiModelContext(appId);
  }

  /// Returns active bounded MCP UI model-context entries stored for [key].
  List<McpUiModelContext> mcpUiModelContexts(AcpSessionKey key) =>
      _controllerFor(key)?.mcpUiModelContexts ?? const <McpUiModelContext>[];

  /// Returns all active MCP UI model-context blocks for [key], stamped with
  /// `AcpAnnotations(audience: ['assistant'])` so they can be prepended to the
  /// next prompt without rendering inside the user's chat bubble.
  List<AcpContentBlock> mcpUiModelContextPromptBlocks(AcpSessionKey key) {
    final contexts = mcpUiModelContexts(key);
    if (contexts.isEmpty) return const <AcpContentBlock>[];
    return List<AcpContentBlock>.unmodifiable(<AcpContentBlock>[
      for (final context in contexts) ...context.toPromptBlocks(),
    ]);
  }

  /// Sends [content] as a prompt on [key], prepending any active assistant-only
  /// MCP UI model-context blocks stored for that session.
  ///
  /// Both the chat composer and MCP App `ui/message` callbacks route through
  /// this entry point so app-triggered prompts include attached model context.
  Future<AcpPromptResult> promptWithMcpUiModelContext(
    AcpSessionKey key,
    List<AcpContentBlock> content, {
    void Function(String localMessageId)? onQueued,
  }) {
    final mcpContextBlocks = mcpUiModelContextPromptBlocks(key);
    final promptContent = mcpContextBlocks.isEmpty
        ? content
        : <AcpContentBlock>[...mcpContextBlocks, ...content];
    return prompt(key, promptContent, onQueued: onQueued);
  }

  /// Replaces a queued prompt's content on [key], prepending any active
  /// assistant-only MCP UI model-context blocks stored for that session.
  bool replaceQueuedPromptWithMcpUiModelContext(
    AcpSessionKey key,
    String localMessageId,
    List<AcpContentBlock> content,
  ) {
    final mcpContextBlocks = mcpUiModelContextPromptBlocks(key);
    final promptContent = mcpContextBlocks.isEmpty
        ? content
        : <AcpContentBlock>[...mcpContextBlocks, ...content];
    return replaceQueuedPrompt(key, localMessageId, promptContent);
  }

  bool _shouldHandleMcpUiEvent(
    _SessionController controller,
    McpUiToolEvent event,
  ) {
    final attachment = controller.attachment;
    final eventSessionId = event.sessionId;
    if (eventSessionId != null && eventSessionId.isNotEmpty) {
      final matches = controller.state.key.acpSessionId == eventSessionId;
      if (matches) {
        attachment.bindMcpUiEventOwner(
          event.eventId,
          controller.state.key.value,
        );
      }
      return matches;
    }

    final boundOwnerKey = attachment.mcpUiEventOwner(event.eventId);
    if (boundOwnerKey != null) {
      return controller.state.key.value == boundOwnerKey;
    }

    final siblings = _controllers.values
        .where(
          (candidate) =>
              !candidate._disposed &&
              identical(candidate.attachment, attachment) &&
              candidate.state.attached,
        )
        .toList(growable: false);
    if (siblings.isEmpty) return false;
    final _SessionController owner;
    if (siblings.length == 1) {
      owner = siblings.first;
    } else {
      final activePrompts = siblings
          .where(
            (candidate) => candidate.state.promptStatus != AcpPromptStatus.idle,
          )
          .toList(growable: false);
      final selectedActive = activePrompts.firstWhereOrNull(
        (candidate) => candidate.state.key.value == _selectedKeyValue,
      );
      final selected = siblings.firstWhereOrNull(
        (candidate) => candidate.state.key.value == _selectedKeyValue,
      );
      owner =
          selectedActive ??
          activePrompts.firstOrNull ??
          selected ??
          siblings.first;
    }
    attachment.bindMcpUiEventOwner(event.eventId, owner.state.key.value);
    return identical(owner, controller);
  }

  /// Completes an `agent` sign-in [method] on [key]'s live connection.
  ///
  /// Completes with `null` once the agent accepted `authenticate`, after which
  /// the session leaves the authentication-required state; otherwise with a
  /// safe, displayable error. Never throws, so the UI may stop waiting.
  Future<AcpSessionError?> authenticateSession(
    AcpSessionKey key,
    AcpAuthMethod method, {
    AcpRequestCancellation? cancellation,
    void Function(AcpAuthBrowserLaunch launch)? onBrowserLaunch,
  }) async {
    final controller = _controllerFor(key);
    if (controller == null) return _untrackedSessionError;
    final error = await controller.authenticateWithMethod(
      method,
      cancellation: cancellation,
      onBrowserLaunch: onBrowserLaunch,
    );
    if (error == null) controller.clearAuthenticationRequired();
    return error;
  }

  /// Builds the interactive login for a `terminal` sign-in [method] on [key].
  ///
  /// Returns `null` when the session is not tracked or the method cannot be
  /// run literally.
  AcpTerminalAuthLaunch? terminalAuthenticationLaunch(
    AcpSessionKey key,
    AcpAuthMethod method,
  ) => _controllerFor(key)?.terminalAuthLaunch(method);

  /// Stops [key]'s remote bridge when no live session here uses it, so the
  /// next reconnect starts a fresh agent process.
  ///
  /// Used after a `terminal` sign-in that followed a failed reconnect: the
  /// agent that refused the session may keep the credentials it started
  /// with, and reattaching would reach that same process. Best effort; a
  /// bridge that is already gone needs nothing.
  Future<void> stopUnusedBridge(
    AcpSessionKey key, {
    bool Function()? stillWanted,
  }) => _runOnBridges<void>([key.bridge], () async {
    if (stillWanted?.call() == false) return const _Done(null);
    final inUse = _controllers.values.any(
      (controller) =>
          controller.bridgeKey == key.bridge && controller.state.isLive,
    );
    if (inUse) return const _Done(null);
    final stopping = () async {
      try {
        await _connector.stopBridge(
          key.hostId,
          key.bridgeId,
          cancelled: stillWanted == null ? null : () => !stillWanted(),
        );
      } on Object catch (error) {
        _diagnostics.warning(
          'acp.manager',
          'sign_in_bridge_stop_failed',
          fields: {'hostId': key.hostId, 'errorType': error.runtimeType},
        );
      }
    }();
    _trackBridgeWork(key.bridge, stopping);
    return _Continue(stopping);
  });

  /// Whether another live session currently shares [key]'s remote bridge.
  bool isBridgeShared(AcpSessionKey key) {
    final current = _controllerFor(key);
    if (current == null) return false;
    return _controllers.values.any(
      (other) =>
          !identical(other, current) && other.bridgeKey == current.bridgeKey,
    );
  }

  /// Restarts [key]'s remote agent process on a fresh bridge and resumes the
  /// same ACP session so it runs the currently installed version of the agent.
  ///
  /// Refuses cleanly when the session is not live/ready, has active work or
  /// queued prompts, cannot resume stored sessions, or shares its bridge with
  /// another live session.
  Future<AcpSessionLaunchResult> restartSession(
    AcpSessionKey key, {
    AcpAuthenticationChooser? chooseAuthentication,
    ValueChanged<AcpSessionKey>? onSessionPublished,
  }) => _runOnBridges(
    [key.bridge],
    () => _restartSession(
      _currentKey(key),
      chooseAuthentication: chooseAuthentication,
      onSessionPublished: onSessionPublished,
    ),
  );

  Future<_LaneStep<AcpSessionLaunchResult>> _restartSession(
    AcpSessionKey key, {
    required AcpAuthenticationChooser? chooseAuthentication,
    required ValueChanged<AcpSessionKey>? onSessionPublished,
  }) async {
    final controller = _controllers[key.value];
    if (controller == null) {
      return _Done(AcpSessionLaunchFailed(key, _untrackedSessionError));
    }
    _Done<AcpSessionLaunchResult> refuse(
      AcpSessionErrorKind kind,
      String message,
    ) => _Done(
      AcpSessionLaunchFailed(
        key,
        AcpSessionError(kind: kind, message: message),
      ),
    );
    _Done<AcpSessionLaunchResult>? checkPreconditions() {
      if (!identical(_controllers[key.value], controller)) {
        return _Done(AcpSessionLaunchFailed(key, _untrackedSessionError));
      }
      final currentState = controller.state;
      if (!currentState.isLive ||
          currentState.status != AcpConnectionStatus.ready ||
          controller.isHeldElsewhere ||
          controller.attachment.isTerminated) {
        return refuse(
          AcpSessionErrorKind.bridgeUnavailable,
          'Reconnect this session before restarting it.',
        );
      }
      if (!isNativeAcpSessionIdleForRestart(
        currentState,
        hasQueuedPrompts: controller.hasQueuedPrompts,
      )) {
        return refuse(
          AcpSessionErrorKind.unknown,
          'Wait for the current turn to finish before restarting.',
        );
      }
      if (!isNativeAcpSessionResumableForRestart(currentState)) {
        return refuse(
          AcpSessionErrorKind.unsupportedCapability,
          'This agent cannot resume sessions across a restart.',
        );
      }
      final shared = _controllers.values.any(
        (other) =>
            !identical(other, controller) && other.bridgeKey == key.bridge,
      );
      if (shared) {
        return refuse(
          AcpSessionErrorKind.unknown,
          'Close other chats sharing this agent before restarting.',
        );
      }
      return null;
    }

    if (checkPreconditions() case final failure?) {
      return failure;
    }

    _ResolvedLaunch? launch = controller._currentLaunch;
    if (!isAcpAppDefinedProviderId(key.providerId)) {
      final current = await _resolveLaunch(
        key.providerId,
        origin: controller._origin,
      );
      switch (current) {
        case _ResolvedLaunch():
          launch = current;
        case _LaunchError(:final error):
          return _Done(AcpSessionLaunchFailed(key, error));
      }
      // Recheck synchronously after awaiting custom provider resolution so a
      // prompt, disconnect, or shared chat that arrived during the await is
      // never cut off when we reserve replacement below.
      if (checkPreconditions() case final failure?) {
        return failure;
      }
    }
    if (launch.argv.isEmpty) {
      return refuse(
        AcpSessionErrorKind.unknown,
        'This agent cannot be restarted because its launch command is missing.',
      );
    }

    // Prevent prompts from racing into the stopping controller before the
    // bridge shuts down.
    controller._replacementSessionId = key.acpSessionId;
    final cwd = controller._cwd;
    final workspace = controller._workspace.withoutInitialConfigOptions();
    final permissionPolicy = controller._permissionPolicy;
    _diagnostics.info(
      'acp.manager',
      'restart_session',
      fields: {'hostId': key.hostId},
    );
    final reservation = _reserveSlot();
    final initialLaunch = launch;
    final pending = () async {
      final replaceInPlace = await _supportsInPlaceBridgeReplacement(
        key.hostId,
        controller._origin,
      );
      var restart = initialLaunch;
      var refreshedExecutable = false;
      if (isAcpAppDefinedProviderId(key.providerId)) {
        try {
          final refreshedArgv = await _resolveRestartLaunchArgv(
            hostId: key.hostId,
            origin: initialLaunch.origin,
            providerId: key.providerId,
            launchArgv: initialLaunch.argv,
          );
          if (refreshedArgv != null) {
            restart = _ResolvedLaunch(
              origin: initialLaunch.origin,
              providerId: initialLaunch.providerId,
              label: initialLaunch.label,
              argv: refreshedArgv,
            );
            refreshedExecutable = true;
          }
        } on Object catch (error) {
          controller._endReplacement();
          reservation.release();
          return AcpSessionLaunchFailed(key, _mapBridgeError(error));
        }
      }
      // Recheck ownership and session preconditions after awaiting remote
      // capability/executable probes so a concurrent takeover, disconnect, or
      // remote turn cannot have its work terminated.
      if (checkPreconditions() case final failure?) {
        controller._endReplacement();
        reservation.release();
        return failure.value;
      }
      AcpLegacyRestartWorkspaceRelease? releaseLegacyWorkspaceGuard;
      var replacementStarted = false;
      try {
        final AcpSessionLaunchResult restarted;
        var startFreshSession =
            key.acpSessionId.isEmpty || controller.isConfirmedEmptyForRestart;
        var hasConfirmedHistory =
            !startFreshSession &&
            !controller.canFallbackToFreshSessionOnMissing;
        var fallbackToFreshSessionOnMissing =
            !startFreshSession && !hasConfirmedHistory;
        var previousTitle = startFreshSession
            ? null
            : controller.state.title?.trim();
        if (replaceInPlace) {
          restarted = await _replaceBridgeAndSession(
            key: key,
            controller: controller,
            launch: restart,
            cwd: cwd,
            permissionPolicy: permissionPolicy,
            preserveHostYoloPermissions:
                controller._preserveHostYoloPermissions,
            workspace: workspace,
            chooseAuthentication: chooseAuthentication,
            onSessionPublished: onSessionPublished,
            reservation: reservation,
            refreshBridgeExecutable: !refreshedExecutable,
            recheckBeforeSuspend: () => checkPreconditions()?.value,
            startFreshSession: startFreshSession,
            fallbackToFreshSessionOnMissing: fallbackToFreshSessionOnMissing,
            hadConfirmedHistory: hasConfirmedHistory,
            publishProvisional: true,
            pendingHandoffContext: controller.state.pendingHandoffContext,
          );
        } else {
          try {
            releaseLegacyWorkspaceGuard =
                await _acquireLegacyRestartWorkspaceGuard(
                  key.hostId,
                  origin: controller._origin,
                  cwd: cwd,
                );
          } on Object catch (error) {
            controller._endReplacement();
            reservation.release();
            return AcpSessionLaunchFailed(key, _mapBridgeError(error));
          }
          // Another device can take over or start work while creating the
          // temporary keep-alive window.
          if (checkPreconditions() case final failure?) {
            controller._endReplacement();
            reservation.release();
            return failure.value;
          }
          startFreshSession =
              key.acpSessionId.isEmpty || controller.isConfirmedEmptyForRestart;
          hasConfirmedHistory =
              !startFreshSession &&
              !controller.canFallbackToFreshSessionOnMissing;
          fallbackToFreshSessionOnMissing =
              !startFreshSession && !hasConfirmedHistory;
          previousTitle = startFreshSession
              ? null
              : controller.state.title?.trim();
          final carriedHandoff = controller.state.pendingHandoffContext;
          try {
            await _stopForLegacyRestart(key, restart.origin);
          } on Object catch (error) {
            controller._endReplacement();
            reservation.release();
            return AcpSessionLaunchFailed(key, _mapBridgeError(error));
          }
          restarted = await _startBridgeAndSession(
            hostId: key.hostId,
            launch: restart,
            cwd: cwd,
            confirmInstall: null,
            existingSessionId: startFreshSession ? null : key.acpSessionId,
            restartMode: controller._antigravityRestartMode,
            permissionPolicy: permissionPolicy,
            preserveHostYoloPermissions:
                controller._preserveHostYoloPermissions,
            workspace: workspace,
            chooseAuthentication: chooseAuthentication,
            onSessionPublished: onSessionPublished,
            reservation: reservation,
            fallbackToFreshSessionOnMissing: fallbackToFreshSessionOnMissing,
            hadConfirmedHistory: hasConfirmedHistory,
            publishProvisional: true,
            pendingHandoffContext: carriedHandoff,
          );
        }
        if (restarted case AcpSessionLaunchStarted(key: final nextKey)) {
          replacementStarted = true;
          final resumed = _controllers[nextKey.value];
          final startedFresh =
              startFreshSession || (resumed?._fellBackToFreshSession ?? false);
          if (!startedFresh &&
              resumed != null &&
              previousTitle != null &&
              previousTitle.isNotEmpty &&
              (resumed.state.title?.trim().isEmpty ?? true)) {
            resumed._update((s) => s.copyWith(title: previousTitle));
            await _recordRecent(resumed.state);
          }
          await _recentSessions.remove(key);
          _diagnostics.info(
            'acp.manager',
            'session_restarted',
            fields: {
              'hostId': key.hostId,
              'inPlace': replaceInPlace,
              'freshSession': startedFresh,
            },
          );
        }
        return restarted;
      } finally {
        await releaseLegacyWorkspaceGuard?.call(
          replacementStarted: replacementStarted,
        );
      }
    }();
    _trackBridgeWork(key.bridge, pending);
    return _Continue(pending);
  }

  /// Hands off [key]'s conversation to a fresh native chat with [providerId],
  /// keeping the chat in the same MonkeyMux window when the server supports
  /// in-place bridge replacement and no other live session shares [key]'s
  /// bridge.
  ///
  /// Carries [pendingHandoffContext] onto the new session and emits a rekey
  /// event so any unsent composer draft follows the conversation even if its
  /// chat view is not currently mounted.
  Future<AcpSessionLaunchResult> handOffSession(
    AcpSessionKey key, {
    required String providerId,
    required String cwd,
    MonkeyMuxInstallConfirmation? confirmInstall,
    AcpAuthenticationChooser? chooseAuthentication,
    AcpLaunchCommand? launchCommandOverride,
    String? providerLabelOverride,
    bool autoApprovePermissions = false,
    AcpPermissionPolicy? permissionPolicy,
    AcpSessionWorkspaceOptions? workspace,
    AcpPendingHandoffContext? pendingHandoffContext,
    ValueChanged<AcpSessionKey>? onSessionPublished,
  }) async {
    if (_disposed) throw const AcpConnectionClosedException();
    final sourceController = _controllerFor(key);
    final resolvedPolicy =
        permissionPolicy ??
        (autoApprovePermissions
            ? AcpPermissionPolicy.yolo
            : sourceController?._effectivePermissionPolicy ??
                  await _rememberedPermissionPolicy(key.hostId, providerId) ??
                  AcpPermissionPolicy.ask);
    final effectiveYolo = resolvedPolicy == AcpPermissionPolicy.yolo;
    final launch = await _resolveLaunch(
      providerId,
      origin: sourceController?._origin,
      launchCommandOverride: launchCommandOverride,
      startInYoloMode: effectiveYolo,
    );
    if (launch is _LaunchError) {
      return AcpSessionLaunchFailed(key, launch.error);
    }
    final resolved = _withProviderLabel(
      launch as _ResolvedLaunch,
      providerLabelOverride,
    );
    final workingDirectory = await _resolveWorkingDirectory(
      key.hostId,
      resolved.startsInHomeDirectory ? '~' : cwd,
    );
    if (workingDirectory.error case final error?) {
      return AcpSessionLaunchFailed(key, error);
    }
    final resolvedWorkspace = await _resolveWorkspace(
      key.hostId,
      cwd: workingDirectory.value!,
      options: workspace,
    );
    if (resolvedWorkspace.error case final error?) {
      return AcpSessionLaunchFailed(key, error);
    }
    return _runOnBridges(
      [key.bridge],
      () => _handOffSession(
        _currentKey(key),
        launch: resolved,
        cwd: workingDirectory.value!,
        workspace: resolvedWorkspace.value!,
        permissionPolicy: resolvedPolicy,
        preserveHostYoloPermissions: effectiveYolo,
        inheritPermissionPolicy: true,
        refreshBridgeExecutable: launchCommandOverride == null,
        confirmInstall: confirmInstall,
        chooseAuthentication: chooseAuthentication,
        pendingHandoffContext: pendingHandoffContext,
        onSessionPublished: onSessionPublished,
      ),
    );
  }

  Future<_LaneStep<AcpSessionLaunchResult>> _handOffSession(
    AcpSessionKey key, {
    required _ResolvedLaunch launch,
    required String cwd,
    required _ResolvedWorkspace workspace,
    required AcpPermissionPolicy permissionPolicy,
    required bool preserveHostYoloPermissions,
    required bool inheritPermissionPolicy,
    required bool refreshBridgeExecutable,
    required MonkeyMuxInstallConfirmation? confirmInstall,
    required AcpAuthenticationChooser? chooseAuthentication,
    required AcpPendingHandoffContext? pendingHandoffContext,
    required ValueChanged<AcpSessionKey>? onSessionPublished,
  }) async {
    final controller = _controllers[key.value];
    if (controller == null) {
      return _Done(AcpSessionLaunchFailed(key, _untrackedSessionError));
    }
    _Done<AcpSessionLaunchResult> refuse(
      AcpSessionErrorKind kind,
      String message,
    ) => _Done(
      AcpSessionLaunchFailed(
        key,
        AcpSessionError(kind: kind, message: message),
      ),
    );
    _Done<AcpSessionLaunchResult>? checkPreconditions() {
      if (!identical(_controllers[key.value], controller)) {
        return _Done(AcpSessionLaunchFailed(key, _untrackedSessionError));
      }
      final currentState = controller.state;
      if (!currentState.isLive ||
          currentState.status != AcpConnectionStatus.ready ||
          controller.isHeldElsewhere ||
          controller.attachment.isTerminated) {
        return refuse(
          AcpSessionErrorKind.bridgeUnavailable,
          'Reconnect this session before handing off.',
        );
      }
      if (currentState.promptStatus != AcpPromptStatus.idle ||
          controller.hasQueuedPrompts) {
        return refuse(
          AcpSessionErrorKind.unknown,
          'Stop the current turn before handing off.',
        );
      }
      controller._flushPendingSessionUpdates();
      if (controller._effectivePermissionPolicy.index <
          permissionPolicy.index) {
        return refuse(
          AcpSessionErrorKind.unknown,
          'Permission settings changed while starting the handoff. Try again.',
        );
      }
      return null;
    }

    if (checkPreconditions() case final failure?) {
      return failure;
    }

    // Prevent prompts from racing into the outgoing controller and prevent
    // MonkeyMux window-close recovery from dismissing the chat during swap.
    controller._replacementSessionId = key.acpSessionId;
    _diagnostics.info(
      'acp.manager',
      'hand_off_session',
      fields: {'hostId': key.hostId},
    );
    final reservation = _reserveSlot();
    final pending = () async {
      final shared = _controllers.values.any(
        (other) =>
            !identical(other, controller) && other.bridgeKey == key.bridge,
      );
      final replaceInPlace =
          !shared &&
          await _supportsInPlaceBridgeReplacement(
            key.hostId,
            controller._origin,
          );
      if (checkPreconditions() case final failure?) {
        controller._endReplacement();
        reservation.release();
        return failure.value;
      }
      var publishedAny = false;
      void publish(AcpSessionKey next) {
        publishedAny = true;
        _rekey(key, next);
        _notifyPublished(onSessionPublished, next);
      }

      AcpLegacyRestartWorkspaceRelease? releaseLegacyWorkspaceGuard;
      var replacementStarted = false;
      try {
        final AcpSessionLaunchResult handedOff;
        if (replaceInPlace) {
          handedOff = await _replaceBridgeAndSession(
            key: key,
            controller: controller,
            launch: launch,
            cwd: cwd,
            permissionPolicy: permissionPolicy,
            preserveHostYoloPermissions: preserveHostYoloPermissions,
            inheritPermissionPolicy: inheritPermissionPolicy,
            workspace: workspace,
            confirmInstall: confirmInstall,
            chooseAuthentication: chooseAuthentication,
            onSessionPublished: publish,
            reservation: reservation,
            refreshBridgeExecutable: refreshBridgeExecutable,
            recheckBeforeSuspend: () => checkPreconditions()?.value,
            startFreshSession: true,
            publishProvisional: true,
            pendingHandoffContext: pendingHandoffContext,
          );
          if (handedOff case AcpSessionLaunchStarted(key: final nextKey)) {
            replacementStarted = true;
            if (!publishedAny) _rekey(key, nextKey);
          }
        } else {
          if (!shared) {
            try {
              releaseLegacyWorkspaceGuard =
                  await _acquireLegacyRestartWorkspaceGuard(
                    key.hostId,
                    origin: controller._origin,
                    cwd: cwd,
                  );
            } on Object catch (error) {
              controller._endReplacement();
              reservation.release();
              return AcpSessionLaunchFailed(key, _mapBridgeError(error));
            }
            if (checkPreconditions() case final failure?) {
              controller._endReplacement();
              reservation.release();
              return failure.value;
            }
          }
          if (releaseLegacyWorkspaceGuard != null) {
            // An older MonkeyMux server without in-place bridge replacement:
            // keep the workspace alive with the guard window while swapping.
            try {
              await _stopForLegacyRestart(key, launch.origin);
            } on Object catch (error) {
              controller._endReplacement();
              reservation.release();
              return AcpSessionLaunchFailed(key, _mapBridgeError(error));
            }
            handedOff = await _startBridgeAndSession(
              hostId: key.hostId,
              launch: launch,
              cwd: cwd,
              confirmInstall: confirmInstall,
              existingSessionId: null,
              permissionPolicy: permissionPolicy,
              preserveHostYoloPermissions: preserveHostYoloPermissions,
              inheritPermissionPolicy: inheritPermissionPolicy,
              workspace: workspace,
              chooseAuthentication: chooseAuthentication,
              onSessionPublished: publish,
              reservation: reservation,
              publishProvisional: true,
              pendingHandoffContext: pendingHandoffContext,
            );
            if (handedOff case AcpSessionLaunchStarted(key: final nextKey)) {
              replacementStarted = true;
              if (!publishedAny) _rekey(key, nextKey);
            }
          } else {
            // Either a shared bridge (fork) or no MonkeyMux workspace: start
            // the target agent first so a failure leaves the current chat
            // intact, then stop the outgoing session.
            handedOff = await _startBridgeAndSession(
              hostId: key.hostId,
              launch: launch,
              cwd: cwd,
              confirmInstall: confirmInstall,
              existingSessionId: null,
              permissionPolicy: permissionPolicy,
              preserveHostYoloPermissions: preserveHostYoloPermissions,
              inheritPermissionPolicy: inheritPermissionPolicy,
              workspace: workspace,
              chooseAuthentication: chooseAuthentication,
              reservation: reservation,
              pendingHandoffContext: pendingHandoffContext,
            );
            if (handedOff case AcpSessionLaunchStarted(key: final nextKey)) {
              replacementStarted = true;
              publish(nextKey);
              try {
                await _stopAll([key]);
              } on Object catch (error) {
                if (!_disposed &&
                    identical(_controllers[key.value], controller)) {
                  controller._endReplacement();
                }
                _diagnostics.warning(
                  'acp.manager',
                  'hand_off_stop_previous_failed',
                  fields: {
                    'hostId': key.hostId,
                    'errorType': error.runtimeType,
                  },
                );
              }
            } else if (!_disposed &&
                identical(_controllers[key.value], controller)) {
              controller._endReplacement();
            }
          }
        }
        if (handedOff is AcpSessionLaunchStarted) {
          _diagnostics.info(
            'acp.manager',
            'session_handed_off',
            fields: {'hostId': key.hostId, 'inPlace': replaceInPlace},
          );
        }
        return handedOff;
      } finally {
        await releaseLegacyWorkspaceGuard?.call(
          replacementStarted: replacementStarted,
        );
      }
    }();
    _trackBridgeWork(key.bridge, pending);
    return _Continue(pending);
  }

  Future<AcpLegacyRestartWorkspaceRelease?> _acquireLegacyRestartWorkspaceGuard(
    int hostId, {
    required AcpWindowOrigin? origin,
    String? cwd,
  }) async {
    final Object connector = _connector;
    if (connector is! AcpInPlaceBridgeReplacementConnector) return null;
    _requireCurrentOrigin(origin);
    return connector.acquireLegacyRestartWorkspaceGuard(
      hostId,
      origin: origin,
      cwd: cwd,
    );
  }

  Future<List<String>?> _resolveRestartLaunchArgv({
    required int hostId,
    required AcpWindowOrigin? origin,
    required String providerId,
    required List<String> launchArgv,
  }) async {
    final Object connector = _connector;
    if (connector is! AcpInPlaceBridgeReplacementConnector) return null;
    return connector.resolveRestartLaunchArgv(
      hostId: hostId,
      origin: origin,
      providerId: providerId,
      launchArgv: launchArgv,
    );
  }

  Future<bool> _supportsInPlaceBridgeReplacement(
    int hostId,
    AcpWindowOrigin? origin,
  ) async {
    final Object connector = _connector;
    if (connector is! AcpInPlaceBridgeReplacementConnector) return false;
    return connector.supportsInPlaceBridgeReplacement(hostId, origin: origin);
  }

  /// Restarts [key]'s agent after a `terminal` sign-in finished outside the
  /// ACP connection, or when refreshing authentication on an agent that does
  /// not advertise `auth.status`.
  ///
  /// The running agent may keep the authentication state it started with, so
  /// the spec's terminal flow ends by reconnecting and reinitializing. This
  /// stops the session's bridge and resumes the same ACP session in a fresh
  /// agent process with the same launch command, directory, and workspace;
  /// the result carries the new key.
  ///
  /// When [requireRestart] is `false` (after a completed sign-in) and another
  /// live session shares the bridge or the launch command is unavailable, the
  /// session is only marked signed in because stopping the bridge would end
  /// the sibling session. When [requireRestart] is `true` (an unverified
  /// refresh), the authentication failure is preserved and restarting fails or
  /// is blocked instead of clearing authentication without verifying it.
  Future<AcpSessionLaunchResult> restartAfterSignIn(
    AcpSessionKey key, {
    bool requireRestart = false,
  }) => _runOnBridges(
    [key.bridge],
    // The session may have been named while its setup was awaited.
    () => _restartAfterSignIn(_currentKey(key), requireRestart: requireRestart),
  );

  Future<_LaneStep<AcpSessionLaunchResult>> _restartAfterSignIn(
    AcpSessionKey key, {
    required bool requireRestart,
  }) async {
    final controller = _controllers[key.value];
    if (controller == null) {
      return _Done(AcpSessionLaunchFailed(key, _untrackedSessionError));
    }
    final sharingKeys = [
      for (final entry in _controllers.entries)
        if (!identical(entry.value, controller) &&
            entry.value.bridgeKey == key.bridge)
          entry.key,
    ]..sort();
    final shared = sharingKeys.isNotEmpty;
    _ResolvedLaunch? launch = controller._currentLaunch;
    AcpSessionError? launchError;
    if (!isAcpAppDefinedProviderId(key.providerId)) {
      // A custom agent restarts only with the name and command approved
      // now; if its definition changed or went away, a completed sign-in
      // only marks the session signed in while a refresh preserves the
      // authentication failure.
      final current = await _resolveLaunch(
        key.providerId,
        origin: controller._origin,
      );
      if (current is _ResolvedLaunch) {
        launch = current;
      } else {
        launch = null;
        if (current is _LaunchError) launchError = current.error;
      }
    }
    if (shared || launch == null || launch.argv.isEmpty) {
      if (requireRestart) {
        if (shared) {
          return _Done(
            AcpSessionLaunchBlocked(
              AcpConcurrencyRequiresChoice(blockingSessionKeys: sharingKeys),
            ),
          );
        }
        return _Done(
          AcpSessionLaunchFailed(
            key,
            launchError ??
                const AcpSessionError(
                  kind: AcpSessionErrorKind.unknown,
                  message:
                      'Could not refresh sign-in because this agent cannot be '
                      'restarted.',
                ),
          ),
        );
      }
      controller.clearAuthenticationRequired();
      return _Done(AcpSessionLaunchStarted(key));
    }
    if (!identical(_controllers[key.value], controller)) {
      return _Done(AcpSessionLaunchFailed(key, _untrackedSessionError));
    }
    // Prevent prompts from racing into the stopping controller before the
    // bridge shuts down.
    controller._replacementSessionId = key.acpSessionId;
    final cwd = controller._cwd;
    final workspace = controller._workspace.withoutInitialConfigOptions();
    final permissionPolicy = controller._permissionPolicy;
    _diagnostics.info(
      'acp.manager',
      'restart_after_sign_in',
      fields: {'hostId': key.hostId},
    );
    // The stopped session's slot passes to the restarted one. Stopping it
    // and starting the new agent both run outside the queue.
    final reservation = _reserveSlot();
    final restart = launch;
    final pending = () async {
      final replaceInPlace = await _supportsInPlaceBridgeReplacement(
        key.hostId,
        controller._origin,
      );
      if (_disposed || !identical(_controllers[key.value], controller)) {
        controller._endReplacement();
        reservation.release();
        return AcpSessionLaunchFailed(
          key,
          _disposed
              ? _mapBridgeError(const AcpConnectionClosedException())
              : _untrackedSessionError,
        );
      }
      AcpLegacyRestartWorkspaceRelease? releaseLegacyWorkspaceGuard;
      var replacementStarted = false;
      try {
        final AcpSessionLaunchResult restarted;
        var startFreshSession =
            key.acpSessionId.isEmpty || controller.isConfirmedEmptyForRestart;
        var hasConfirmedHistory =
            !startFreshSession &&
            !controller.canFallbackToFreshSessionOnMissing;
        var fallbackToFreshSessionOnMissing =
            !startFreshSession && !hasConfirmedHistory;
        if (replaceInPlace) {
          restarted = await _replaceBridgeAndSession(
            key: key,
            controller: controller,
            launch: restart,
            cwd: cwd,
            permissionPolicy: permissionPolicy,
            preserveHostYoloPermissions:
                controller._preserveHostYoloPermissions,
            workspace: workspace,
            reservation: reservation,
            startFreshSession: startFreshSession,
            fallbackToFreshSessionOnMissing: fallbackToFreshSessionOnMissing,
            hadConfirmedHistory: hasConfirmedHistory,
            publishProvisional: true,
            pendingHandoffContext: controller.state.pendingHandoffContext,
          );
        } else {
          try {
            releaseLegacyWorkspaceGuard =
                await _acquireLegacyRestartWorkspaceGuard(
                  key.hostId,
                  origin: controller._origin,
                  cwd: cwd,
                );
          } on Object catch (error) {
            controller._endReplacement();
            reservation.release();
            return AcpSessionLaunchFailed(key, _mapBridgeError(error));
          }
          if (_disposed || !identical(_controllers[key.value], controller)) {
            controller._endReplacement();
            reservation.release();
            return AcpSessionLaunchFailed(
              key,
              _disposed
                  ? _mapBridgeError(const AcpConnectionClosedException())
                  : _untrackedSessionError,
            );
          }
          startFreshSession =
              key.acpSessionId.isEmpty || controller.isConfirmedEmptyForRestart;
          hasConfirmedHistory =
              !startFreshSession &&
              !controller.canFallbackToFreshSessionOnMissing;
          fallbackToFreshSessionOnMissing =
              !startFreshSession && !hasConfirmedHistory;
          final carriedHandoff = controller.state.pendingHandoffContext;
          try {
            await _stopForLegacyRestart(key, restart.origin);
          } on Object catch (error) {
            controller._endReplacement();
            reservation.release();
            return AcpSessionLaunchFailed(key, _mapBridgeError(error));
          }
          restarted = await _startBridgeAndSession(
            hostId: key.hostId,
            launch: restart,
            cwd: cwd,
            confirmInstall: null,
            existingSessionId: startFreshSession ? null : key.acpSessionId,
            restartMode: controller._antigravityRestartMode,
            permissionPolicy: permissionPolicy,
            preserveHostYoloPermissions:
                controller._preserveHostYoloPermissions,
            workspace: workspace,
            reservation: reservation,
            fallbackToFreshSessionOnMissing: fallbackToFreshSessionOnMissing,
            hadConfirmedHistory: hasConfirmedHistory,
            publishProvisional: true,
            pendingHandoffContext: carriedHandoff,
          );
        }
        if (restarted is AcpSessionLaunchStarted) {
          replacementStarted = true;
          await _recentSessions.remove(key);
        }
        return restarted;
      } finally {
        await releaseLegacyWorkspaceGuard?.call(
          replacementStarted: replacementStarted,
        );
      }
    }();
    _trackBridgeWork(key.bridge, pending);
    return _Continue(pending);
  }

  /// Ends the agent's signed-in state through [key] when the agent advertises
  /// `auth.logout`.
  ///
  /// Completes with `null` on success; afterwards new sessions require signing
  /// in again, and active-session requests may fail with authentication
  /// errors that surface the sign-in action. Never throws.
  Future<AcpSessionError?> logout(AcpSessionKey key) async {
    final controller = _controllerFor(key);
    if (controller == null) return _untrackedSessionError;
    return controller.logout();
  }

  /// Asks [key]'s live agent to refresh its sign-in state through `auth/status`.
  ///
  /// When [waitForChange] is set, waits up to that duration for a follow-up
  /// `auth/status_update` push if the immediate answer is still
  /// unauthenticated or unknown. Returns `null` when the session is not live
  /// or the agent does not advertise `auth.status`. Never throws.
  Future<AcpAuthStatus?> refreshAuthStatus(
    AcpSessionKey key, {
    Duration? waitForChange,
  }) async {
    final controller = _controllerFor(key);
    if (controller == null) return null;
    return controller.refreshAuthStatus(
      waitForChange: waitForChange ?? _authStatusRefreshWait,
    );
  }

  /// Asks [key]'s live agent for its account's usage limits through unstable
  /// `quota/status`, which updates [AcpSessionState.quota]. Never throws.
  Future<void> refreshQuota(AcpSessionKey key) =>
      _controllerFor(key)?.refreshQuota() ?? Future.value();

  /// Retitles [key]'s session through unstable `session/set_title`, when the
  /// agent advertises `sessionCapabilities.title`.
  ///
  /// The title the agent stored (it may normalize it) becomes the session's
  /// title and is saved with its recent-session record, as a
  /// `session_info_update` title is. Returns a safe error instead of
  /// throwing.
  Future<AcpSessionError?> renameSession(AcpSessionKey key, String title) {
    final controller = _controllers[key.value];
    if (controller == null) return Future.value(_untrackedSessionError);
    return controller.rename(title);
  }

  /// Lists the model providers [key]'s agent can route through (unstable
  /// `providers/list`). Throws [AcpModelProviderException].
  Future<List<AcpProviderInfo>> listModelProviders(AcpSessionKey key) =>
      _modelProviderController(key).listModelProviders();

  /// The model provider settings saved for [key]'s agent on its host.
  Future<List<AcpModelProviderOverride>> savedModelProviders(
    AcpSessionKey key,
  ) async =>
      await _modelProviders?.read(key.hostId, key.providerId) ??
      const <AcpModelProviderOverride>[];

  /// Sends [override] to [key]'s agent (`providers/set`, or
  /// `providers/disable` for a disabled one) and, once the agent accepts
  /// it, saves it so each new process of this agent on this host gets it
  /// before its first session. Running sessions may keep their routing.
  /// Throws [AcpModelProviderException].
  Future<void> saveModelProvider(
    AcpSessionKey key,
    AcpModelProviderOverride override,
  ) async {
    final error = AcpModelProviderValidation.override(override);
    if (error != null) throw AcpModelProviderException(error);
    await _modelProviderController(key).applyModelProvider(override);
    await _modelProviders?.save(key.hostId, key.providerId, override);
    _diagnostics.info(
      'acp.providers',
      'provider_saved',
      fields: {
        'disabled': override.disabled,
        'headerCount': override.headers.length,
      },
    );
  }

  /// Stops sending the saved setting for [providerId] to new processes of
  /// [key]'s agent. The running agent keeps its current routing.
  Future<void> forgetModelProvider(AcpSessionKey key, String providerId) =>
      _modelProviders?.remove(key.hostId, key.providerId, providerId) ??
      Future<void>.value();

  _SessionController _modelProviderController(AcpSessionKey key) =>
      _controllers[key.value] ??
      (throw const AcpModelProviderException('This chat is no longer open.'));

  Future<int> Function(AcpClient client)? _savedModelProviderApplier(
    int hostId,
    String agentId, {
    bool Function()? cancelled,
    bool requireSavedRouting = false,
    String? recoveryBridgeId,
    String? recoverySessionId,
  }) {
    final store = _modelProviders;
    if (store == null) return null;
    return (client) async {
      if (recoveryBridgeId != null) {
        // A previous writer can finish loading or disconnect during the
        // handshake. Check the actual claim after this client initializes.
        if (cancelled?.call() == true ||
            !(client.initialization?.agentCapabilities.providers ?? false)) {
          return 0;
        }
        final current = await _connector.bridgeStatus(hostId, recoveryBridgeId);
        if (!current.recoveryPending ||
            current.id != recoveryBridgeId ||
            current.providerId != agentId ||
            current.sessionId != null ||
            current.state != MonkeyMuxAcpProviderState.running ||
            current.clientCount != 1 ||
            recoverySessionId == null ||
            current.hasTurnInFlightFor(recoverySessionId) ||
            !current.reportsSession(recoverySessionId)) {
          return 0;
        }
      }
      return applySavedAcpModelProviders(
        store: store,
        client: client,
        hostId: hostId,
        agentId: agentId,
        diagnostics: _diagnostics,
        cancelled: cancelled,
        requireSavedRouting: requireSavedRouting,
      );
    };
  }

  /// Detaches locally from [key] while leaving the remote bridge running.
  ///
  /// [reason] is recorded on the session; see [AcpSessionState.detachReason].
  /// An [AcpDetachReason.authLock] detach does nothing unless the app is
  /// locked ([setAppLocked]) when it runs.
  Future<void> detachSession(
    AcpSessionKey key, {
    AcpDetachReason reason = AcpDetachReason.user,
  }) {
    // Nothing queued is sent once a detach is asked for, even when the
    // session's setup finishes first; reopening it sends the rest.
    final held = _holdDispatch([key]);
    final requested = _controllerFor(key) != null;
    return _runOnBridges<void>([key.bridge], () async {
      // Its first attach failed while this waited: nothing is left attached.
      if (requested && _controllerFor(key) == null) return const _Done(null);
      final controller = _requireController(key);
      // A lock detach that waited for a load is moot once the app unlocked.
      if (reason == AcpDetachReason.authLock && !_appLocked) {
        return const _Done(null);
      }
      await controller.detach(reason);
      return const _Done(null);
    }).whenComplete(() => _releaseDispatch(held));
  }

  /// Stops [keys]' sessions sending queued prompts until a stop or detach
  /// asked for now is done.
  List<_SessionController> _holdDispatch(Iterable<AcpSessionKey> keys) {
    final held = [for (final key in keys) _controllerFor(key)].nonNulls
        .toList(growable: false);
    for (final controller in held) {
      controller._dispatchHolds++;
    }
    return held;
  }

  void _releaseDispatch(List<_SessionController> held) {
    for (final controller in held) {
      controller._dispatchHolds--;
      if (_disposed) continue;
      if (controller._dispatchHolds == 0 && controller._queueResendDeferred) {
        controller._queueResendDeferred = false;
        if (!controller._disposed &&
            controller.state.attached &&
            controller.state.status == AcpConnectionStatus.ready) {
          controller._resendQueueOps();
        }
      }
      unawaited(controller._drainPromptQueue());
    }
  }

  /// Explicitly stops the remote bridge for [key] and releases resources.
  Future<void> stopSession(AcpSessionKey key) => _stopSessions([key]);

  // Workspace lookup waits for this exact migration while it is in flight.
  // The window snapshot, independent of this map, identifies restored chats.
  final _recentBridgeMoves = <String, Future<void>>{};

  Future<void> _moveRecentBridge(
    AcpSessionKey key,
    List<String> previous,
  ) async {
    try {
      await _recentSessions.moveToBridge(key, previous);
    } on Object catch (error) {
      _diagnostics.warning(
        'acp.manager',
        'recent_move_failed',
        fields: {'errorType': error.runtimeType},
      );
    }
  }

  final _bridgeAdoptions = <String, Future<void>>{};

  // A helper may replace the bridge while the app is closed. Keep only
  // the reported aliases and read a predecessor on demand during recovery.
  final _recoveryPredecessors = <AcpSessionKey, List<String>>{};

  Future<AcpSessionState?> _readRecoveryPredecessor(AcpSessionKey key) async {
    final previous = _recoveryPredecessors[key];
    if (previous == null) return null;
    for (final id in previous.reversed) {
      final old = AcpSessionKey(
        host: key.host,
        provider: key.provider,
        bridgeId: id,
        acpSessionId: key.acpSessionId,
      );
      final (saved, epoch) = await _readSavedChat(old);
      if (epoch != _savedChatEpoch || _appLocked || _disposed) return null;
      if (saved != null && saved.chat.key == old) return saved.chat.state;
    }
    return null;
  }

  /// Waits for a prior bridge's teardown before choosing the default chat.
  Future<void>? pendingBridgeAdoption(AcpSessionKey key) =>
      _bridgeAdoptions[key.value];

  /// Moves a detached conversation to the new bridge reported for its
  /// restored window. Keep the transcript, draft and detach reason while
  /// waiting for the next open. A fork on the same old bridge stays separate.
  void adoptRestoredBridge(
    AcpSessionKey key, {
    required List<String> previousBridgeIds,
  }) {
    if (_disposed || key.acpSessionId.isEmpty || previousBridgeIds.isEmpty) {
      return;
    }
    if (key.providerId == AcpBuiltinProviderIds.antigravity &&
        _savedChats != null) {
      _recoveryPredecessors[key] = List.unmodifiable(previousBridgeIds);
      while (_recoveryPredecessors.length > _maxSessionListEntries) {
        _recoveryPredecessors.remove(_recoveryPredecessors.keys.first);
      }
    }
    _recentBridgeMoves.putIfAbsent(
      key.value,
      () => _moveRecentBridge(key, previousBridgeIds).whenComplete(() {
        unawaited(_recentBridgeMoves.remove(key.value));
      }),
    );
    if (_controllers.containsKey(key.value) ||
        _bridgeAdoptions.containsKey(key.value)) {
      return;
    }
    for (final id in previousBridgeIds.reversed) {
      final old = AcpSessionKey(
        host: key.host,
        provider: key.provider,
        bridgeId: id,
        acpSessionId: key.acpSessionId,
      );
      final controller = _controllers[old.value];
      if (controller == null) continue;
      if (controller._dispatchHolds > 0 ||
          (controller.state.status == AcpConnectionStatus.detached &&
              controller._holdsAttachment) ||
          _hasBridgeWork({old.bridge.value, key.bridge.value})) {
        // A detach publishes before releasing its lease. Join the lifecycle
        // queue behind it and recheck both identities once it settles.
        _bridgeAdoptions[key.value] = _finishBridgeAdoption(old, key)
            .whenComplete(() {
              unawaited(_bridgeAdoptions.remove(key.value));
            });
      } else {
        _adoptDetachedController(old, key);
      }
      return;
    }
  }

  Future<void> _finishBridgeAdoption(
    AcpSessionKey old,
    AcpSessionKey key,
  ) async {
    try {
      await _runOnBridges<void>([old.bridge, key.bridge], () async {
        _adoptDetachedController(old, key);
        return const _Done(null);
      });
    } on AcpConnectionClosedException {
      // The session manager was disposed while the detach finished.
    }
  }

  void _adoptDetachedController(AcpSessionKey old, AcpSessionKey key) {
    final controller = _controllers[old.value];
    if (controller == null ||
        _controllers.containsKey(key.value) ||
        controller.state.status != AcpConnectionStatus.detached ||
        controller._holdsAttachment ||
        controller._replacementSessionId != null ||
        _closedWindowBridges.contains(old.bridge.value) ||
        _closedWindowBridges.contains(key.bridge.value)) {
      return;
    }
    _controllers.remove(old.value);
    controller
      .._key = key
      .._state = controller.state.copyWith(key: key)
      .._commitPublishedState();
    _controllers[key.value] = controller;
    if (_selectedKeyValue == old.value) _selectedKeyValue = key.value;
    _recordSuccessor(old.value, key.value);
    _rekey(old, key);
    _emit();
  }

  /// Returns the key [key]'s session is currently tracked under.
  ///
  /// A provisional setup key can be replaced when the agent names its session.
  AcpSessionKey resolveCurrentKey(AcpSessionKey key) => _currentKey(key);

  /// Whether the chat is waiting for its own replacement bridge to start.
  /// Losing the old window during that operation does not dismiss the chat.
  bool isReplacingBridge(AcpSessionKey key) {
    final controller = _controllerFor(key);
    // A restart reserves the current conversation. A different id means
    // resumeSessionInPlace is loading another conversation on this bridge.
    return controller != null &&
        controller._replacementSessionId == controller.state.key.acpSessionId;
  }

  Future<AcpSessionLaunchResult> _trackWindowReconnect(
    int hostId,
    String bridgeId,
    Future<AcpSessionLaunchResult> result,
  ) {
    _reconnectingWindows[result] = AcpBridgeKey(
      host: AcpHostKey(hostId),
      bridgeId: bridgeId,
    ).value;
    return result.whenComplete(() {
      _reconnectingWindows.remove(result);
      _trimClosedWindows();
    });
  }

  void _trimClosedWindows() {
    final excess = _closedWindowBridges.length - _maxSetupFailures;
    if (excess <= 0) return;
    final expired = _closedWindowBridges
        .take(excess)
        .where((id) => !_reconnectingWindows.containsValue(id))
        .toList();
    _closedWindowBridges.removeAll(expired);
  }

  /// Whether a local close or an earlier window event owns this teardown.
  bool isClosingMuxWindow(AcpBridgeKey bridge) =>
      _closedWindowBridges.contains(bridge.value);

  /// Notes that the user is closing [bridgeId]'s MonkeyMux window, before
  /// the close is sent. Nothing queued in its sessions is sent from now on,
  /// even if a setup finishes first, and a setup on it that fails ended on
  /// purpose: no chat shows it as failed and nothing reports it, wherever
  /// it was started. Call the returned function if the window stays open.
  VoidCallback closingMuxWindow({
    required int hostId,
    required String bridgeId,
  }) {
    final value = AcpBridgeKey(
      host: AcpHostKey(hostId),
      bridgeId: bridgeId,
    ).value;
    _closedWindowBridges
      ..remove(value)
      ..add(value);
    _trimClosedWindows();
    // Held until its sessions are released with the window.
    final held = [
      for (final controller in _controllers.values.toSet())
        if (controller.bridgeKey.value == value) controller,
    ];
    for (final controller in held) {
      controller._dispatchHolds++;
    }
    var withdrawn = false;
    return () {
      if (withdrawn) return;
      withdrawn = true;
      _closedWindowBridges.remove(value);
      _releaseDispatch(held);
    };
  }

  /// Releases every local session owned by a MonkeyMux window that is about to
  /// be closed. The mux close command owns remote bridge termination; tearing
  /// down locally first prevents its expected socket closure from entering the
  /// transport reconnect backoff. A setup this ends is not a failure; see
  /// [closingMuxWindow].
  ///
  /// A setup or history load still running on the bridge is ended here, not
  /// waited for. Its agent may never answer, and the window's bridge is going
  /// away: waiting would hold the release until the request timed out, with
  /// the transport trying to reconnect to a bridge that no longer exists.
  Future<void> releaseSessionsForClosingMuxWindow({
    required int hostId,
    required String bridgeId,
  }) async {
    closingMuxWindow(hostId: hostId, bridgeId: bridgeId);
    final bridge = AcpBridgeKey(host: AcpHostKey(hostId), bridgeId: bridgeId);
    if (_hasBridgeWork({bridge.value})) {
      // Closing the connection fails the request the work is waiting on.
      final attachment = _attachments.remove(bridge.value);
      try {
        await attachment?.forceClose();
      } on Object catch (error) {
        _diagnostics.warning(
          'acp.manager',
          'closing_window_attachment_close_failed',
          fields: {'hostId': hostId, 'errorType': error.runtimeType},
        );
      }
    }
    return _runOnBridges<void>([bridge], () async {
      final keys = _controllers.values
          .where(
            (controller) =>
                controller.state.key.hostId == hostId &&
                controller.state.key.bridgeId == bridgeId,
          )
          .map((controller) => controller.state.key)
          .toList(growable: false);
      await _stopAll(keys, stopRemoteBridges: false);
      // Also of chats that were not opened here since the app started.
      _savedChatEpoch++;
      _readAheadChats.removeWhere(
        (_, reopened) => reopened.chat.key.bridge == bridge,
      );
      _recoveryPredecessors.removeWhere((key, _) => key.bridge == bridge);
      unawaited(_savedChats?.forgetBridge(hostId, bridgeId));
      return const _Done(null);
    });
  }

  /// Closes the ACP session on the agent (when supported) and stops the bridge.
  Future<void> closeSession(AcpSessionKey key) {
    // Nothing queued is sent once a close is asked for.
    final held = _holdDispatch([key]);
    return _runOnBridges<void>([key.bridge], () async {
      final controller = _controllerFor(key);
      if (controller == null) return const _Done(null);
      // The agent's answer, and the stop after it, run outside the queue
      // as work on this bridge, which other operations on it wait for.
      final current = controller.state.key;
      final closing = () async {
        await controller.closeRemoteSession();
        await _stopAll([current]);
      }();
      _trackBridgeWork(current.bridge, closing);
      return _Continue(closing);
    }).whenComplete(() => _releaseDispatch(held));
  }

  /// Deletes the stored ACP session (when supported), stops the bridge, and
  /// removes the recent-session reference.
  Future<void> deleteSession(AcpSessionKey key) {
    // Nothing queued is sent once a delete is asked for.
    final held = _holdDispatch([key]);
    return _runOnBridges<void>([key.bridge], () async {
      final current = _currentKey(key);
      final controller = _controllers[current.value];
      final deleting = () async {
        controller?.attachment.sessionPageCache.forgetSession(
          current.acpSessionId,
        );
        await controller?.deleteRemoteSession();
        controller?._savesCopies = false;
        _forgetSavedChat(current);
        await _stopAll([current]);
        await _recentSessions.remove(current);
      }();
      _trackBridgeWork(current.bridge, deleting);
      return _Continue(deleting);
    }).whenComplete(() => _releaseDispatch(held));
  }

  /// Archives [key]'s active session on the remote agent (unstable
  /// `session/archive`), closes the local live session cleanly, and removes it
  /// from recent sessions.
  ///
  /// Throws [StateError] when no live session controller is attached, or
  /// [AcpUnsupportedCapabilityException] if the agent does not advertise
  /// `sessionCapabilities.archive`. A remote `-32002` (session not found) is
  /// logged and still cleans up local tracking.
  Future<void> archiveSession(AcpSessionKey key) {
    final held = _holdDispatch([key]);
    return _runOnBridges<void>([key.bridge], () async {
      final current = _currentKey(key);
      final controller = _controllers[current.value];
      if (controller == null ||
          !controller.state.isLive ||
          controller.attachment.isTerminated) {
        throw StateError('Session is not attached.');
      }
      final archiving = () async {
        await controller.archiveRemoteSession();
        // Also when its window cannot be stopped.
        controller._savesCopies = false;
        _forgetSavedChat(current);
        _forgetSessionFromPageCaches(
          hostId: current.hostId,
          providerId: current.providerId,
          acpSessionId: current.acpSessionId,
          bridgeKey: current.bridge,
        );
        try {
          await _stopAll([current]);
          if (current.acpSessionId.isNotEmpty) {
            await _removeRecentsForSessionId(
              hostId: current.hostId,
              providerId: current.providerId,
              acpSessionId: current.acpSessionId,
              originBridge: current.bridge,
            );
          } else {
            await _recentSessions.remove(current);
          }
        } on Object catch (error) {
          _diagnostics.warning(
            'acp.manager',
            'archive_cleanup_failed',
            fields: {'errorType': error.runtimeType},
          );
        }
      }();
      _trackBridgeWork(current.bridge, archiving);
      return _Continue(archiving);
    }).whenComplete(() => _releaseDispatch(held));
  }

  /// Archives a stored or active session [acpSessionId] through [key]'s live
  /// agent connection (unstable `session/archive`).
  ///
  /// Returns `null` on success or a safe [AcpSessionError] (including for
  /// `-32002` when the session is unknown/deleted/expired). Never throws.
  Future<AcpSessionError?> archiveRemoteSession(
    AcpSessionKey key,
    String acpSessionId, {
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final controller = _controllerFor(key);
    if (controller == null) return _untrackedSessionError;
    if (!(controller._knownInitialization?.agentCapabilities.session.archive ??
        false)) {
      return const AcpSessionError(
        kind: AcpSessionErrorKind.unsupportedCapability,
        message: 'This agent does not support archiving sessions.',
      );
    }
    if (!controller.state.isLive || controller.attachment.isTerminated) {
      return const AcpSessionError(
        kind: AcpSessionErrorKind.transport,
        message: 'The agent connection closed.',
        retryable: true,
      );
    }
    try {
      await controller.attachment.client.archiveSession(
        acpSessionId,
        timeout: timeout,
      );
    } on AcpRemoteException catch (error) {
      if (error.code == -32002) {
        _diagnostics.info(
          'acp.session',
          'archive_not_found',
          fields: {'errorCode': error.code},
        );
        return const AcpSessionError(
          kind: AcpSessionErrorKind.protocol,
          message: 'This session is no longer available.',
        );
      }
      _diagnostics.warning(
        'acp.session',
        'archive_failed',
        fields: {'errorType': error.runtimeType, 'errorCode': error.code},
      );
      return controller._mapClientError(error);
    } on Object catch (error) {
      _diagnostics.warning(
        'acp.session',
        'archive_failed',
        fields: {'errorType': error.runtimeType},
      );
      return controller._mapClientError(error);
    }
    _diagnostics.info('acp.session', 'session_archived');
    for (final candidate in _controllers.values) {
      final open = candidate.state.key;
      if (open.bridge == key.bridge && open.acpSessionId == acpSessionId) {
        candidate._savesCopies = false;
      }
    }
    _forgetSavedChat(
      AcpSessionKey.of(
        hostId: key.hostId,
        providerId: key.providerId,
        bridgeId: key.bridgeId,
        acpSessionId: acpSessionId,
      ),
    );
    _forgetSessionFromPageCaches(
      hostId: key.hostId,
      providerId: key.providerId,
      acpSessionId: acpSessionId,
      bridgeKey: key.bridge,
    );
    try {
      // Only stop controllers on the originating bridge so two profiles with
      // separate backing stores that reuse a session id cannot stop each other.
      final matchingKeys = [
        for (final candidate in _controllers.values)
          if (candidate.state.key.bridge == key.bridge &&
              candidate.state.key.acpSessionId == acpSessionId)
            candidate.state.key,
      ];
      if (matchingKeys.isNotEmpty) {
        await _stopSessions(matchingKeys);
      }
      await _removeRecentsForSessionId(
        hostId: key.hostId,
        providerId: key.providerId,
        acpSessionId: acpSessionId,
        originBridge: key.bridge,
      );
    } on Object catch (error) {
      _diagnostics.warning(
        'acp.manager',
        'archive_cleanup_failed',
        fields: {'errorType': error.runtimeType},
      );
    }
    return null;
  }

  /// Restores an archived session [acpSessionId] to unarchived status through
  /// [key]'s live agent connection (unstable `session/unarchive`).
  ///
  /// Never loads or resumes the session. Returns `null` on success or a safe
  /// [AcpSessionError] (including for `-32002`). Never throws.
  Future<AcpSessionError?> unarchiveRemoteSession(
    AcpSessionKey key,
    String acpSessionId, {
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final controller = _controllerFor(key);
    if (controller == null) return _untrackedSessionError;
    if (!(controller._knownInitialization?.agentCapabilities.session.archive ??
        false)) {
      return const AcpSessionError(
        kind: AcpSessionErrorKind.unsupportedCapability,
        message: 'This agent does not support archiving sessions.',
      );
    }
    if (!controller.state.isLive || controller.attachment.isTerminated) {
      return const AcpSessionError(
        kind: AcpSessionErrorKind.transport,
        message: 'The agent connection closed.',
        retryable: true,
      );
    }
    try {
      await controller.attachment.client.unarchiveSession(
        acpSessionId,
        timeout: timeout,
      );
      _forgetSessionFromPageCaches(
        hostId: key.hostId,
        providerId: key.providerId,
        acpSessionId: acpSessionId,
        bridgeKey: key.bridge,
      );
      _diagnostics.info('acp.session', 'session_unarchived');
      return null;
    } on AcpRemoteException catch (error) {
      if (error.code == -32002) {
        _diagnostics.info(
          'acp.session',
          'unarchive_not_found',
          fields: {'errorCode': error.code},
        );
        return const AcpSessionError(
          kind: AcpSessionErrorKind.protocol,
          message: 'This session is no longer available.',
        );
      }
      _diagnostics.warning(
        'acp.session',
        'unarchive_failed',
        fields: {'errorType': error.runtimeType, 'errorCode': error.code},
      );
      return controller._mapClientError(error);
    } on Object catch (error) {
      _diagnostics.warning(
        'acp.session',
        'unarchive_failed',
        fields: {'errorType': error.runtimeType},
      );
      return controller._mapClientError(error);
    }
  }

  void _forgetSessionFromPageCaches({
    required int hostId,
    required String providerId,
    required String acpSessionId,
    AcpBridgeKey? bridgeKey,
  }) {
    if (acpSessionId.isEmpty) return;
    for (final attachment in _attachments.values) {
      if (bridgeKey != null && attachment.bridgeKey != bridgeKey) continue;
      if (attachment.bridgeKey.host.hostId == hostId &&
          attachment.providerId == providerId) {
        attachment.sessionPageCache.forgetSession(acpSessionId);
      }
    }
  }

  Future<void> _removeRecentsForSessionId({
    required int hostId,
    required String providerId,
    required String acpSessionId,
    AcpBridgeKey? originBridge,
  }) async {
    try {
      // Never remove a recent belonging to a different live bridge that also
      // has an active session with the same id (e.g. a separate profile store).
      final protectedBridges = <String>{
        for (final candidate in _controllers.values)
          if (candidate.state.key.hostId == hostId &&
              candidate.state.key.providerId == providerId &&
              candidate.state.key.acpSessionId == acpSessionId &&
              (originBridge == null ||
                  candidate.state.key.bridge != originBridge))
            candidate.state.key.bridgeId,
      };
      final recents = await _recentSessions.list();
      for (final ref in recents) {
        if (ref.hostId == hostId &&
            ref.providerId == providerId &&
            ref.acpSessionId == acpSessionId &&
            !protectedBridges.contains(ref.bridgeId)) {
          await _recentSessions.remove(ref.key);
        }
      }
    } on Object catch (error) {
      _diagnostics.warning(
        'acp.manager',
        'recent_remove_failed',
        fields: {'errorType': error.runtimeType},
      );
    }
  }

  /// Forks [key] into a new ACP session on the same bridge, when supported.
  ///
  /// Returns the new session's launch result. The original session is not
  /// disturbed. Forking counts as a new live session for concurrency; the
  /// sessions in [replace] are stopped first to free a slot.
  ///
  /// With [cursorId], the fork keeps only the history before that session
  /// cursor. It must be one the agent announced on [key] that currently
  /// grants `fork`; any other id fails without asking the agent. [paged] is
  /// that cursor as an earlier part of the conversation has it, which came
  /// from the host in a page.
  Future<AcpSessionLaunchResult> forkSession(
    AcpSessionKey key, {
    List<AcpSessionKey> replace = const <AcpSessionKey>[],
    String? cursorId,
    AcpSessionCursor? paged,
  }) async {
    // A fork from a point the agent no longer offers fails before anything
    // is stopped for it.
    bool staleCursor(_SessionController controller) =>
        cursorId != null &&
        !(controller.sessionCursor(cursorId, paged)?.canFork ?? false);
    if (_controllerFor(key) case final controller?
        when staleCursor(controller)) {
      return AcpSessionLaunchFailed(key, _staleForkCursorError);
    }
    try {
      await _stopSessions(replace);
    } on Object catch (error) {
      return AcpSessionLaunchFailed(key, _mapBridgeError(error));
    }
    return _runOnBridges([key.bridge], () async {
      // The session may have been named while its setup was awaited.
      final controller = _controllerFor(key);
      if (controller == null) {
        return _Done(
          AcpSessionLaunchFailed(
            key,
            const AcpSessionError(
              kind: AcpSessionErrorKind.unknown,
              message: 'Session is not tracked.',
            ),
          ),
        );
      }
      if (staleCursor(controller)) {
        return _Done(AcpSessionLaunchFailed(key, _staleForkCursorError));
      }
      final decision = _evaluate('\u0000fork');
      if (_blockedByStartingLaunch(decision)) {
        return _Continue(
          _reservationsChanged().then(
            (_) => forkSession(key, cursorId: cursorId, paged: paged),
          ),
        );
      }
      if (decision is AcpConcurrencyRequiresChoice) {
        return _Done(AcpSessionLaunchBlocked(decision));
      }
      // The fork's setup runs outside the queue, holding its slot until the
      // forked session is tracked.
      final reservation = _reserveSlot();
      final pending = () async {
        try {
          return await controller.fork(cursorId: cursorId, paged: paged);
        } finally {
          reservation.release();
        }
      }();
      _trackBridgeWork(controller.bridgeKey, pending);
      return _Continue(pending);
    });
  }

  /// Removes the history after [cursorId] from [key]'s session (unstable
  /// `session/rewind`), so that an earlier message can be sent again edited.
  ///
  /// [cursorId] must be one the agent announced on [key] that currently
  /// grants `rewind`; any other id fails without asking the agent, and so
  /// does a session with a turn running or prompts waiting. [paged] is that
  /// cursor as an earlier part of the conversation has it, which came from the
  /// host in a page. The agent stops background work and leaves files as they
  /// are. Prompts sent meanwhile wait here until it is done. Returns a safe
  /// error instead of throwing.
  Future<AcpRewindResult> rewindSession(
    AcpSessionKey key,
    String cursorId, {
    AcpSessionCursor? paged,
  }) {
    final controller = _controllerFor(key);
    if (controller == null) {
      return Future.value((
        error: _untrackedSessionError,
        mayHaveRemoved: false,
      ));
    }
    return controller.rewind(cursorId, paged: paged);
  }

  static const _staleRewindCursorError = AcpSessionError(
    kind: AcpSessionErrorKind.protocol,
    message: 'The agent can no longer go back to this message.',
  );

  static const _staleForkCursorError = AcpSessionError(
    kind: AcpSessionErrorKind.protocol,
    message: 'The agent can no longer fork from this point.',
  );

  /// Returns the explicit launch profile argument (for example `work`) for
  /// [key] when its provider uses launch profiles and the running bridge was
  /// launched with one; returns `null` when using the default profile or when
  /// unknown.
  String? launchProfileForSession(AcpSessionKey key) {
    final provider = acpBuiltinProviderForId(key.providerId);
    final support = provider?.launchProfileSupport;
    if (support == null) return null;
    final controller = _controllerFor(key);
    final argv = controller?._launchArgv;
    if (argv != null &&
        argv.length >= 3 &&
        (argv[1] == support.profileOption ||
            argv[1] == support.shortProfileOption) &&
        isValidAcpLaunchProfileName(argv[2])) {
      return argv[2];
    }
    final label = (controller?.state ?? state.byKeyValue(key.value))
        ?.providerLabel
        .trim();
    if (label == null || label.isEmpty) return null;
    final prefix = '${provider!.label} · ';
    if (!label.startsWith(prefix)) return null;
    final suffix = label.substring(prefix.length).trim();
    if (suffix == 'Default') return support.defaultProfileArgument;
    if (isValidAcpLaunchProfileName(suffix)) return suffix;
    return null;
  }

  /// Lists one bounded page of stored sessions from [key]'s running agent,
  /// slicing oversized agent responses through [AcpSessionPageCache].
  Future<AcpSessionListResult> listStoredSessionsPage(
    AcpSessionKey key, {
    String? cwd,
    String? cursor,
    Duration timeout = const Duration(seconds: 8),
  }) async {
    final controller = _controllerFor(key);
    if (controller == null || !controller.state.isLive) {
      throw StateError('Session is not attached.');
    }
    final client = controller.attachment.client;
    return controller.attachment.sessionPageCache.fetchPage(
      cwd: cwd,
      cursor: cursor,
      fetchFromAgent: ({cwd, cursor}) =>
          client.listSessions(cwd: cwd, cursor: cursor, timeout: timeout),
    );
  }

  /// Lists stored sessions that [key]'s running agent reports, newest first.
  ///
  /// The agent answers from its own store, so every id is one it can load.
  /// Sessions for [cwd] are preferred; when the agent knows none there, all
  /// of its sessions are listed. Reads at most [max] sessions. If the page
  /// limit stops the search before [max] with a pending continuation,
  /// [onPageLimitReached] tells callers that the result is incomplete.
  ///
  /// Throws [AcpUnsupportedCapabilityException] when the agent does not list
  /// sessions, and [StateError] when the session is not attached.
  Future<List<AcpSessionInfo>> listStoredSessions(
    AcpSessionKey key, {
    required int max,
    String? cwd,
    AcpSessionArchiveFilter? archived,
    void Function()? onPageLimitReached,
    Duration timeout = const Duration(seconds: 8),
  }) async {
    final controller = _controllerFor(key);
    if (controller == null || !controller.state.isLive) {
      throw StateError('Session is not attached.');
    }
    final supportsArchive =
        controller
            .attachment
            .initialization
            ?.agentCapabilities
            .session
            .archive ??
        false;
    if (archived == AcpSessionArchiveFilter.only && !supportsArchive) {
      return const <AcpSessionInfo>[];
    }
    final effectiveArchived = supportsArchive ? archived : null;
    final client = controller.attachment.client;
    final pageCache = controller.attachment.sessionPageCache;
    var hitPageLimit = false;
    Future<List<AcpSessionInfo>> read(String? scope) async {
      final sessions = <AcpSessionInfo>[];
      final seen = <String>{};
      String? cursor;
      // Bounded so a provider that keeps returning a cursor cannot loop.
      for (var page = 0; page < _maxStoredSessionPages; page++) {
        final result = await pageCache.fetchPage(
          cwd: scope,
          cursor: cursor,
          fetchFromAgent: ({cwd, cursor}) => client.listSessions(
            cwd: cwd,
            cursor: cursor,
            archived: effectiveArchived,
            timeout: timeout,
          ),
        );
        for (final session in result.sessions) {
          if (seen.add(session.sessionId)) sessions.add(session);
        }
        cursor = result.nextCursor;
        if (cursor == null || cursor.isEmpty || sessions.length >= max) {
          return sessions;
        }
      }
      hitPageLimit = true;
      onPageLimitReached?.call();
      return sessions;
    }

    final scope = cwd?.trim();
    var sessions = scope == null || scope.isEmpty
        ? const <AcpSessionInfo>[]
        : await read(scope);
    if (sessions.isEmpty && !hitPageLimit) sessions = await read(null);
    return sessions.take(max).toList(growable: false);
  }

  static const _maxStoredSessionPages = 8;

  /// Upper bound on rows in a bounded multi-page session listing.
  static const maxStoredSessions =
      _maxStoredSessionPages * kAcpMaxListedSessions;

  /// A live, ready session matching [matches] whose agent advertises the
  /// session capability [advertises], for read-only requests on its client.
  _SessionController? _readyController(
    bool Function(AcpSessionKey key) matches,
    bool Function(AcpSessionCapabilities capabilities) advertises,
  ) {
    for (final candidate in _controllers.values) {
      final state = candidate.state;
      final capabilities =
          candidate.attachment.initialization?.agentCapabilities.session;
      if (matches(state.key) &&
          state.isLive &&
          state.status == AcpConnectionStatus.ready &&
          !candidate.isHeldElsewhere &&
          !candidate.attachment.isTerminated &&
          capabilities != null &&
          advertises(capabilities)) {
        return candidate;
      }
    }
    return null;
  }

  /// Asks the agent on [bridgeId] whether it holds [acpSessionId] in memory
  /// (unstable `session/status`, which has no side effects).
  ///
  /// Only an agent this app is attached to and that advertises
  /// `sessionCapabilities.status` is asked. `null` means it could not be
  /// asked or did not answer, including `-32002` for a session it does not
  /// know; none of those reads as open.
  Future<AcpSessionStatus?> sessionStatus({
    required int hostId,
    required String bridgeId,
    required String acpSessionId,
    Duration timeout = const Duration(seconds: 5),
  }) async {
    final controller = _readyController(
      (key) => key.hostId == hostId && key.bridgeId == bridgeId,
      (session) => session.status,
    );
    if (controller == null || acpSessionId.isEmpty) return null;
    try {
      return await controller.attachment.client.sessionStatus(
        acpSessionId,
        timeout: timeout,
      );
    } on Object catch (error) {
      _diagnostics.info(
        'acp.manager',
        'session_status_failed',
        fields: {
          'errorType': error.runtimeType,
          if (error is AcpRemoteException) 'errorCode': error.code,
        },
      );
      return null;
    }
  }

  /// Reads the config options a new [providerId] session in [cwd] would
  /// start with (unstable `session/options`), from an agent of that provider
  /// this app already runs on [hostId].
  ///
  /// Returns `null` without a request when no such agent is attached and
  /// ready, or it does not advertise `sessionCapabilities.options`. A new
  /// session starts its own agent, which can answer differently; compare its
  /// setup response with what was sent. Some agents start a runtime to
  /// answer, so call this once per new-session screen, never on a timer.
  ///
  /// Throws when the agent fails or does not answer in time.
  Future<AcpSessionOptions?> newSessionOptions({
    required int hostId,
    required String providerId,
    required String cwd,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final controller = _readyController(
      (key) => key.hostId == hostId && key.providerId == providerId,
      (session) => session.options,
    );
    if (controller == null) return null;
    final workingDirectory = await _resolveWorkingDirectory(hostId, cwd);
    final resolved = workingDirectory.value;
    if (resolved == null) {
      throw const AcpWorkingDirectoryException();
    }
    final startedAt = _clock();
    final options = await controller.attachment.client.sessionOptions(
      cwd: resolved,
      timeout: timeout,
    );
    _diagnostics.info(
      'acp.manager',
      'session_options_read',
      fields: {
        'hostId': hostId,
        'optionCount': options.configOptions.length,
        'durationMs': _clock().difference(startedAt).inMilliseconds,
      },
    );
    return options;
  }

  /// Replaces [key]'s conversation with stored session [acpSessionId], on the
  /// same bridge and agent process.
  ///
  /// The current conversation stays on screen until the stored one has
  /// loaded; a failed load leaves it untouched. When the stored session is
  /// already open in another bridge, that one is selected instead of loading
  /// it a second time. The live-session count does not change, so this never
  /// runs into the concurrency limit.
  ///
  /// [cwd] and [additionalDirectories] are the stored session's own folders;
  /// without them it loads in the current session's folder. [title] names the
  /// session until the agent reports one.
  Future<AcpSessionLaunchResult> resumeSessionInPlace(
    AcpSessionKey key, {
    required String acpSessionId,
    String? cwd,
    List<String>? additionalDirectories,
    String? title,
    bool unarchiveFirst = false,
  }) => _runOnBridges(
    [key.bridge],
    // The session may have been named while its setup was awaited.
    () => _resumeSessionInPlace(
      _currentKey(key),
      acpSessionId: acpSessionId,
      cwd: cwd,
      additionalDirectories: additionalDirectories,
      title: title,
      unarchiveFirst: unarchiveFirst,
    ),
  );

  Future<_LaneStep<AcpSessionLaunchResult>> _resumeSessionInPlace(
    AcpSessionKey key, {
    required String acpSessionId,
    String? cwd,
    List<String>? additionalDirectories,
    String? title,
    bool unarchiveFirst = false,
  }) async {
    final current = _controllers[key.value];
    if (current == null) {
      return _Done(AcpSessionLaunchFailed(key, _untrackedSessionError));
    }
    if (acpSessionId == key.acpSessionId) {
      return _Done(AcpSessionLaunchStarted(key));
    }
    final alreadyOpen = _controllers.values
        .where(
          (other) =>
              !identical(other, current) &&
              other.state.isLive &&
              other.state.key.hostId == key.hostId &&
              other.state.key.providerId == key.providerId &&
              other.state.key.acpSessionId == acpSessionId,
        )
        .firstOrNull;
    if (alreadyOpen != null &&
        alreadyOpen._replacementSessionId != null &&
        _hasBridgeWork({alreadyOpen.bridgeKey.value})) {
      // Its chat is loading another session in its place, after which this
      // one is gone: decide again once that load ends.
      return _Continue(
        _awaitBridgeWork({alreadyOpen.bridgeKey.value}).then(
          (_) => resumeSessionInPlace(
            key,
            acpSessionId: acpSessionId,
            cwd: cwd,
            additionalDirectories: additionalDirectories,
            title: title,
            unarchiveFirst: unarchiveFirst,
          ),
        ),
      );
    }
    if (alreadyOpen != null) {
      _select(alreadyOpen.state.key.value);
      return _Done(AcpSessionLaunchStarted(alreadyOpen.state.key));
    }
    final loading = _controllers.values
        .where(
          (other) =>
              !identical(other, current) &&
              other._replacementSessionId == acpSessionId &&
              other.state.key.hostId == key.hostId &&
              other.state.key.providerId == key.providerId,
        )
        .firstOrNull;
    if (loading != null) {
      // Another chat is loading it: once that load ends, open what it got.
      return _Continue(
        _awaitBridgeWork({loading.bridgeKey.value}).then(
          (_) => resumeSessionInPlace(
            key,
            acpSessionId: acpSessionId,
            cwd: cwd,
            additionalDirectories: additionalDirectories,
            title: title,
            unarchiveFirst: unarchiveFirst,
          ),
        ),
      );
    }
    _Done<AcpSessionLaunchResult> refuse(
      AcpSessionErrorKind kind,
      String message,
    ) => _Done(
      AcpSessionLaunchFailed(
        key,
        AcpSessionError(kind: kind, message: message),
      ),
    );

    final state = current.state;
    if (!state.isLive ||
        state.status != AcpConnectionStatus.ready ||
        current.isHeldElsewhere ||
        current.attachment.isTerminated) {
      return refuse(
        AcpSessionErrorKind.bridgeUnavailable,
        'Reconnect this session before resuming another one.',
      );
    }
    if (state.promptStatus != AcpPromptStatus.idle ||
        state.backgroundWork.agentTurn ||
        current.hasQueuedPrompts) {
      return refuse(
        AcpSessionErrorKind.unknown,
        'Stop the current turn before resuming another session.',
      );
    }
    final caps = current.attachment.initialization?.agentCapabilities;
    if (caps == null || !(caps.loadSession || caps.session.resume)) {
      return refuse(
        AcpSessionErrorKind.unsupportedCapability,
        'This agent cannot load saved sessions.',
      );
    }

    // Reserved from here, in the same turn as the idle check: prompts do not
    // go through the lifecycle queue, so one sent during the awaits below
    // would start a turn the handoff then cuts off.
    current._replacementSessionId = acpSessionId;
    final selectionBaseline = (value: _selectedKeyValue);
    // The load runs outside the queue; operations on this bridge wait for it.
    final pending = () async {
      AcpSessionLaunchResult result;
      try {
        final workingDirectory = await _resolveWorkingDirectory(
          key.hostId,
          cwd == null || cwd.trim().isEmpty ? state.cwd : cwd,
        );
        if (workingDirectory.error case final error?) {
          return AcpSessionLaunchFailed(key, error);
        }
        final workspace = await _resolveWorkspace(
          key.hostId,
          cwd: workingDirectory.value!,
          options: AcpSessionWorkspaceOptions(
            mcpServerIds: current._workspace.mcpServerIds,
            additionalDirectories:
                additionalDirectories ??
                current._workspace.additionalDirectories,
          ),
        );
        if (workspace.error case final error?) {
          return AcpSessionLaunchFailed(key, error);
        }
        if (!identical(_controllers[key.value], current)) {
          return AcpSessionLaunchFailed(key, _untrackedSessionError);
        }

        result = await _attachAndOpen(
          hostId: key.hostId,
          launch: current._currentLaunch,
          bridgeId: key.bridgeId,
          cwd: workingDirectory.value!,
          existingSessionId: acpSessionId,
          confirmInstall: null,
          permissionPolicy: current._permissionPolicy,
          workspace: workspace.value!,
          replacing: current,
          loadStoredSession: true,
          unarchiveFirst: unarchiveFirst,
          selectionBaseline: selectionBaseline,
        );
      } finally {
        // After a failed load this session takes prompts again.
        current._endReplacement();
      }
      if (result is! AcpSessionLaunchStarted) {
        // Nothing will show or answer what the abandoned load asked for.
        await current.attachment.capabilityService?.closeSession(acpSessionId);
      }
      if (result case AcpSessionLaunchStarted(key: final resumedKey)) {
        final resumed = _controllers[resumedKey.value];
        // Carry over a permission-policy change made while it loaded.
        await resumed?.setPermissionPolicy(
          current._permissionPolicy,
          remember: false,
        );
        final hint = title?.trim();
        if (resumed != null &&
            hint != null &&
            hint.isNotEmpty &&
            (resumed.state.title?.trim().isEmpty ?? true)) {
          resumed._update((s) => s.copyWith(title: hint));
          await _recordRecent(resumed.state);
        }
        // The replaced conversation has no view left. Drop its pending
        // requests, and let an agent that can close sessions free it. The
        // close is written to the connection now, ahead of any later load of
        // the same session, but its answer is not awaited: the caller still
        // holds the replaced key and must not wait on an optional request.
        await current.attachment.capabilityService?.closeSession(
          key.acpSessionId,
        );
        unawaited(
          current.closeRemoteSession().catchError((Object _) {
            // Best effort: the stored session is loaded either way.
          }),
        );
        _diagnostics.info(
          'acp.manager',
          'session_resumed_in_place',
          fields: {'hostId': key.hostId, 'bridgeId': key.bridgeId},
        );
      }
      return result;
    }();
    _trackBridgeWork(key.bridge, pending);
    return _Continue(pending);
  }

  /// Loads persisted recent sessions.
  Future<List<AcpRecentSessionRef>> loadRecentSessions() =>
      _recentSessions.list();

  /// Loads the persisted last-selected session key.
  Future<AcpSessionKey?> loadLastSelected() =>
      _recentSessions.getLastSelected();

  static const _untrackedSessionError = AcpSessionError(
    kind: AcpSessionErrorKind.unknown,
    message: 'Session is not tracked.',
  );

  /// Releases every session, attachment, and stream. Idempotent.
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _readAheadExpiry?.cancel();
    _readAheadChats.clear();
    await Future.wait(_sideChats.toList().map((chat) => chat.close()));
    await _mutationQueue.pending;
    final controllers = _controllers.values.toList(growable: false);
    _controllers.clear();
    for (final controller in controllers) {
      // App/provider teardown is a local detach, not an explicit user stop.
      // Leave MonkeyMux and any in-flight agent turn running remotely.
      await controller.disposeLocal(permanent: false);
    }
    final attachments = _attachments.values.toList(growable: false);
    _attachments.clear();
    for (final attachment in attachments) {
      await attachment.forceClose();
    }
    // Setups running outside the queue fail now that their sessions are
    // gone, and clean up on their own: one can be waiting on a sign-in
    // choice that nothing here can answer.
    await _stateController.close();
    await _rekeys.close();
    await _stops.close();
  }

  // ---- internal lifecycle ------------------------------------------------

  Future<String?> _resolveLegacyResumeSessionId(
    int hostId,
    String id,
    AcpLegacyResumeSessionIdResolver resolver,
  ) async {
    try {
      final binding = await _connector.resolveCapabilityBinding(hostId);
      if (binding == null) return id;
      return await resolver(id, readHostFile: binding.fileSystem.read);
    } on Object {
      return id;
    }
  }

  static bool _isBridgeLive(MonkeyMuxAcpBridgeMetadata bridge) =>
      bridge.state != MonkeyMuxAcpProviderState.exited &&
      bridge.state != MonkeyMuxAcpProviderState.stopped &&
      bridge.state != MonkeyMuxAcpProviderState.protocolError;

  /// Atomically replaces [key]'s remote bridge in place while keeping
  /// [controller] tracked and recoverable until replacement is confirmed.
  ///
  /// The local attachment is softly suspended before invoking `replaceBridge`
  /// so stopping the old bridge on the host does not trigger reconnect backoff
  /// or spurious exit errors. If replacement fails while the old bridge is
  /// still live, [controller]'s attachment is restored; if the liveness probe
  /// fails transiently, [controller] stays tracked in a recoverable detached
  /// state. Only once replacement succeeds or the old bridge is confirmed gone
  /// is [controller] removed and permanently disposed.
  Future<AcpSessionLaunchResult> _replaceBridgeAndSession({
    required AcpSessionKey key,
    required _SessionController controller,
    required _ResolvedLaunch launch,
    required String cwd,
    required AcpPermissionPolicy permissionPolicy,
    required _ResolvedWorkspace workspace,
    required _SlotReservation reservation,
    MonkeyMuxInstallConfirmation? confirmInstall,
    AcpAuthenticationChooser? chooseAuthentication,
    ValueChanged<AcpSessionKey>? onSessionPublished,
    bool refreshBridgeExecutable = true,
    AcpSessionLaunchResult? Function()? recheckBeforeSuspend,
    bool startFreshSession = false,
    bool fallbackToFreshSessionOnMissing = false,
    bool hadConfirmedHistory = false,
    bool publishProvisional = false,
    bool preserveHostYoloPermissions = false,
    bool inheritPermissionPolicy = false,
    AcpPendingHandoffContext? pendingHandoffContext,
  }) async {
    final Object connector = _connector;
    if (connector is! AcpInPlaceBridgeReplacementConnector) {
      controller._endReplacement();
      reservation.release();
      return AcpSessionLaunchFailed(
        key,
        const AcpSessionError(
          kind: AcpSessionErrorKind.bridgeUnavailable,
          message: 'In-place bridge replacement is not supported.',
        ),
      );
    }

    var releaseReservationInFinally = true;
    try {
      final startedAt = _clock();
      final resumeResolver = acpBuiltinProviderForId(launch.providerId)
          ?.resolveLegacyResumeSessionId;
      final sessionId = startFreshSession || key.acpSessionId.isEmpty
          ? null
          : resumeResolver != null
          ? await _resolveLegacyResumeSessionId(
              key.hostId,
              key.acpSessionId,
              resumeResolver,
            ).timeout(
              const AcpClientCapabilityLimits().fileTimeout,
              onTimeout: () => key.acpSessionId,
            )
          : key.acpSessionId;

      if (_disposed || !identical(_controllers[key.value], controller)) {
        controller._endReplacement();
        return AcpSessionLaunchFailed(
          key,
          _disposed
              ? _mapBridgeError(const AcpConnectionClosedException())
              : _untrackedSessionError,
        );
      }
      if (recheckBeforeSuspend?.call() case final failure?) {
        controller._endReplacement();
        return failure;
      }

      final wasAttached = controller._holdsAttachment;
      final priorStatus = controller.state.status;
      final priorError = controller.state.error;
      final priorCapabilityService =
          (wasAttached && !controller.attachment.isTerminated) ||
              priorStatus == AcpConnectionStatus.detached
          ? controller.attachment.capabilityService
          : null;
      final priorInitialization =
          controller.attachment.initialization ??
          controller.state.initialization;

      await controller._suspendForBridgeReplacement();
      if (_disposed || !identical(_controllers[key.value], controller)) {
        return AcpSessionLaunchFailed(
          key,
          _disposed
              ? _mapBridgeError(const AcpConnectionClosedException())
              : _untrackedSessionError,
        );
      }

      MonkeyMuxAcpBridgeStartResult startResult;
      try {
        _requireCurrentOrigin(launch.origin);
        startResult = await connector.replaceBridge(
          hostId: key.hostId,
          origin: launch.origin,
          replaceBridgeId: key.bridgeId,
          providerId: launch.providerId,
          providerLabel: launch.label,
          launchArgv: launch.argv,
          cwd: cwd,
          confirmInstall: confirmInstall,
          refreshExecutable: refreshBridgeExecutable,
          resumeSessionId: sessionId,
        );
      } on Object catch (error) {
        _diagnostics.error(
          'acp.manager',
          'bridge_start_failed',
          fields: {'hostId': key.hostId, 'errorType': error.runtimeType},
        );
        final mapped = _mapBridgeError(error);
        if (_disposed || !identical(_controllers[key.value], controller)) {
          return AcpSessionLaunchFailed(
            _disposed ? null : key,
            _disposed
                ? _mapBridgeError(const AcpConnectionClosedException())
                : mapped,
          );
        }
        await _recoverAfterFailedBridgeReplacement(
          key: key,
          controller: controller,
          wasAttached: wasAttached,
          priorStatus: priorStatus,
          priorError: priorError,
          priorCapabilityService: priorCapabilityService,
          priorInitialization: priorInitialization,
        );
        return AcpSessionLaunchFailed(
          identical(_controllers[key.value], controller) ? key : null,
          mapped,
        );
      }

      // A bridge another device's restart began is not this one's to stop.
      final joined = startResult.existing ? sessionId : null;
      final startedBridge = joined == null;
      if (_disposed) {
        await _maybeStopOrphanBridge(
          startedBridge: startedBridge,
          hostId: key.hostId,
          bridgeId: startResult.bridgeId,
        );
        return AcpSessionLaunchFailed(
          null,
          _mapBridgeError(const AcpConnectionClosedException()),
        );
      }

      // Replacement succeeded on the host: the old bridge is stopped and the
      // new bridge owns the window, so permanently retire the old controller
      // before publishing the new one.
      await _retireReplacedController(
        key,
        controller,
        priorCapabilityService: priorCapabilityService,
        emit: false,
      );
      if (_disposed) {
        await _maybeStopOrphanBridge(
          startedBridge: startedBridge,
          hostId: key.hostId,
          bridgeId: startResult.bridgeId,
        );
        return AcpSessionLaunchFailed(
          null,
          _mapBridgeError(const AcpConnectionClosedException()),
        );
      }
      if (joined != null) {
        reservation.release();
        return await _joinRunningSession(
          cancelled: null,
          hostId: key.hostId,
          launch: launch,
          bridgeId: startResult.bridgeId,
          sessionId: joined,
          cwd: cwd,
          permissionPolicy: permissionPolicy,
          workspace: workspace,
          confirmInstall: null,
          chooseAuthentication: chooseAuthentication,
          onSessionPublished: onSessionPublished,
        );
      }

      releaseReservationInFinally = false;
      try {
        return await _attachAndOpen(
          hostId: key.hostId,
          launch: launch,
          bridgeId: startResult.bridgeId,
          cwd: cwd,
          existingSessionId: sessionId,
          confirmInstall: null,
          chooseAuthentication: chooseAuthentication,
          startedBridge: true,
          restartMode: controller._antigravityRestartMode,
          bridgeStartedAt: startedAt,
          permissionPolicy: permissionPolicy,
          preserveHostYoloPermissions: preserveHostYoloPermissions,
          inheritPermissionPolicy: inheritPermissionPolicy,
          workspace: workspace,
          onSessionPublished: onSessionPublished,
          reservation: reservation,
          fallbackToFreshSessionOnMissing:
              sessionId != null && fallbackToFreshSessionOnMissing,
          hadConfirmedHistory: sessionId != null && hadConfirmedHistory,
          publishProvisional: publishProvisional,
          pendingHandoffContext: pendingHandoffContext,
        );
      } finally {
        reservation.release();
      }
    } finally {
      if (releaseReservationInFinally) {
        reservation.release();
      }
    }
  }

  Future<void> _recoverAfterFailedBridgeReplacement({
    required AcpSessionKey key,
    required _SessionController controller,
    required bool wasAttached,
    required AcpConnectionStatus priorStatus,
    required AcpSessionError? priorError,
    required AcpClientCapabilityService? priorCapabilityService,
    required AcpInitializeResult? priorInitialization,
  }) async {
    if (_closedWindowBridges.contains(key.bridge.value)) {
      await _retireReplacedController(
        key,
        controller,
        priorCapabilityService: priorCapabilityService,
        emit: true,
      );
      return;
    }

    MonkeyMuxAcpBridgeMetadata? liveBridge;
    var probeFailed = false;
    try {
      final remoteBridges = await _connector.listBridges(key.hostId);
      final found = remoteBridges.firstWhereOrNull(
        (bridge) => bridge.id == key.bridgeId,
      );
      if (found != null && _isBridgeLive(found)) {
        liveBridge = found;
      }
    } on Object catch (probeError) {
      probeFailed = true;
      _diagnostics.warning(
        'acp.manager',
        'restart_recovery_probe_failed',
        fields: {'hostId': key.hostId, 'errorType': probeError.runtimeType},
      );
    }

    if (_disposed || !identical(_controllers[key.value], controller)) {
      return;
    }
    if (_closedWindowBridges.contains(key.bridge.value)) {
      await _retireReplacedController(
        key,
        controller,
        priorCapabilityService: priorCapabilityService,
        emit: true,
      );
      return;
    }

    if (!probeFailed && liveBridge == null) {
      // The host confirmed the old bridge is no longer running (for example,
      // replaceBridge stopped the old bridge before failing to start the new
      // one). Permanently retire the dead local controller.
      await _retireReplacedController(
        key,
        controller,
        priorCapabilityService: priorCapabilityService,
        emit: true,
      );
      return;
    }

    var shouldDrainPrompts = false;
    if (liveBridge != null && wasAttached && !_appLocked) {
      shouldDrainPrompts = await controller
          ._restoreAfterFailedBridgeReplacement(
            remoteBridge: liveBridge,
            priorStatus: priorStatus,
            priorError: priorError,
            priorCapabilityService: priorCapabilityService,
            priorInitialization: priorInitialization,
          );
    } else if (wasAttached) {
      // Either the liveness probe failed transiently (the old bridge may still
      // be running) or the app locked while restarting: keep the session
      // tracked in a recoverable detached state so reconnecting restores it.
      controller._markDetachedForReplacementRecovery(
        reason: _appLocked
            ? AcpDetachReason.authLock
            : AcpDetachReason.connectionLost,
      );
    }

    if (!_disposed && identical(_controllers[key.value], controller)) {
      controller._endReplacement();
      if (shouldDrainPrompts) {
        unawaited(controller._drainPromptQueue());
      }
    }
  }

  Future<void> _retireReplacedController(
    AcpSessionKey key,
    _SessionController controller, {
    required AcpClientCapabilityService? priorCapabilityService,
    required bool emit,
  }) async {
    if (identical(_controllers[key.value], controller)) {
      _controllers.remove(key.value);
    }
    try {
      await controller._cancelSubscriptions();
      final service =
          priorCapabilityService ?? controller.attachment.capabilityService;
      if (service != null) {
        await Future.wait(
          [
            ...controller._childParents.keys,
            key.acpSessionId,
          ].map(service.closeSession),
        );
        final bridgeStillUsed = _controllers.values.any(
          (other) =>
              !identical(other, controller) && other.bridgeKey == key.bridge,
        );
        if (!bridgeStillUsed) {
          await service.close();
        }
      }
    } finally {
      await controller.disposeLocal();
    }
    _telemetry.sessionEnded(reason: 'stopped');
    if (emit) _emit();
  }

  Future<AcpSessionLaunchResult> _startBridgeAndSession({
    required int hostId,
    required _ResolvedLaunch launch,
    required String cwd,
    required MonkeyMuxInstallConfirmation? confirmInstall,
    required String? existingSessionId,
    required AcpPermissionPolicy permissionPolicy,
    required _ResolvedWorkspace workspace,
    String? restartMode,
    List<AcpSessionKey> pendingStops = const [],
    bool preserveHostYoloPermissions = false,
    bool inheritPermissionPolicy = false,
    bool Function()? cancelled,
    bool unarchiveFirst = false,
    AcpAuthenticationChooser? chooseAuthentication,
    ValueChanged<AcpSessionKey>? onSessionPublished,
    _SlotReservation? reservation,
    bool fallbackToFreshSessionOnMissing = false,
    bool hadConfirmedHistory = false,
    bool publishProvisional = false,
    AcpPendingHandoffContext? pendingHandoffContext,
  }) async {
    try {
      return await _startBridgeAndOpen(
        pendingStops: pendingStops,
        cancelled: cancelled,
        hostId: hostId,
        launch: launch,
        cwd: cwd,
        confirmInstall: confirmInstall,
        existingSessionId: existingSessionId,
        restartMode: restartMode,
        permissionPolicy: permissionPolicy,
        preserveHostYoloPermissions: preserveHostYoloPermissions,
        inheritPermissionPolicy: inheritPermissionPolicy,
        workspace: workspace,
        unarchiveFirst: unarchiveFirst,
        chooseAuthentication: chooseAuthentication,
        onSessionPublished: onSessionPublished,
        reservation: reservation,
        fallbackToFreshSessionOnMissing: fallbackToFreshSessionOnMissing,
        hadConfirmedHistory: hadConfirmedHistory,
        publishProvisional: publishProvisional,
        pendingHandoffContext: pendingHandoffContext,
      );
    } finally {
      reservation?.release();
    }
  }

  Future<AcpSessionLaunchResult> _startBridgeAndOpen({
    required int hostId,
    required List<AcpSessionKey> pendingStops,
    required _ResolvedLaunch launch,
    required String cwd,
    required MonkeyMuxInstallConfirmation? confirmInstall,
    required String? existingSessionId,
    required AcpPermissionPolicy permissionPolicy,
    required _ResolvedWorkspace workspace,
    required bool unarchiveFirst,
    required AcpAuthenticationChooser? chooseAuthentication,
    required ValueChanged<AcpSessionKey>? onSessionPublished,
    required _SlotReservation? reservation,
    String? restartMode,
    bool preserveHostYoloPermissions = false,
    bool inheritPermissionPolicy = false,
    bool Function()? cancelled,
    bool fallbackToFreshSessionOnMissing = false,
    bool hadConfirmedHistory = false,
    bool publishProvisional = false,
    AcpPendingHandoffContext? pendingHandoffContext,
  }) async {
    final startedAt = _clock();
    final resumeResolver = acpBuiltinProviderForId(launch.providerId)
        ?.resolveLegacyResumeSessionId;
    final sessionId = existingSessionId != null && resumeResolver != null
        ? await _resolveLegacyResumeSessionId(
            hostId,
            existingSessionId,
            resumeResolver,
          ).timeout(
            const AcpClientCapabilityLimits().fileTimeout,
            onTimeout: () => existingSessionId,
          )
        : existingSessionId;
    MonkeyMuxAcpBridgeStartResult startResult;
    try {
      if (_disposed) throw const AcpConnectionClosedException();
      // Resolving a legacy Antigravity id can require a remote file read.
      if (cancelled?.call() == true) {
        return const AcpSessionLaunchFailed(
          null,
          acpBackgroundReconnectDeferred,
        );
      }
      _requireCurrentOrigin(launch.origin);
      startResult = await _connector.startBridge(
        cancelled: cancelled,
        origin: launch.origin,
        hostId: hostId,
        providerId: launch.providerId,
        providerLabel: launch.label,
        launchArgv: launch.argv,
        cwd: cwd,
        confirmInstall: confirmInstall,
        resumeSessionId: sessionId,
      );
    } on Object catch (error) {
      _diagnostics.error(
        'acp.manager',
        'bridge_start_failed',
        fields: {'hostId': hostId, 'errorType': error.runtimeType},
      );
      return AcpSessionLaunchFailed(null, _mapBridgeError(error));
    }
    // A bridge that was already running the session is another device's.
    final joined = startResult.existing ? sessionId : null;
    final revoked = cancelled?.call() == true;
    if (_disposed || revoked) {
      await _maybeStopOrphanBridge(
        startedBridge: !startResult.existing,
        hostId: hostId,
        bridgeId: startResult.bridgeId,
      );
      if (revoked) {
        return const AcpSessionLaunchFailed(
          null,
          acpBackgroundReconnectDeferred,
        );
      }
      return AcpSessionLaunchFailed(
        null,
        _mapBridgeError(const AcpConnectionClosedException()),
      );
    }
    if (joined != null) {
      reservation?.release();
      return _joinRunningSession(
        replace: pendingStops,
        cancelled: cancelled,
        hostId: hostId,
        launch: launch,
        bridgeId: startResult.bridgeId,
        sessionId: joined,
        cwd: cwd,
        permissionPolicy: permissionPolicy,
        workspace: workspace,
        confirmInstall: confirmInstall,
        chooseAuthentication: chooseAuthentication,
        onSessionPublished: onSessionPublished,
      );
    }
    if (pendingStops.isNotEmpty) {
      // A new bridge is reserved but not yet attached. If the old chat
      // cannot be stopped, release only the bridge we just created.
      try {
        await _stopSessions(
          pendingStops,
          launchOrigin: launch.origin,
          cancelled: cancelled,
        );
        _requireCurrentOrigin(launch.origin);
        if (_disposed || cancelled?.call() == true) {
          throw const AcpConnectionClosedException();
        }
      } on Object catch (error) {
        await _maybeStopOrphanBridge(
          startedBridge: !startResult.existing,
          hostId: hostId,
          bridgeId: startResult.bridgeId,
        );
        return AcpSessionLaunchFailed(null, _mapBridgeError(error));
      }
    }
    return _attachAndOpen(
      cancelled: cancelled,
      hostId: hostId,
      launch: launch,
      bridgeId: startResult.bridgeId,
      cwd: cwd,
      existingSessionId: sessionId,
      confirmInstall: confirmInstall,
      chooseAuthentication: chooseAuthentication,
      startedBridge: true,
      restartMode: restartMode,
      bridgeStartedAt: startedAt,
      permissionPolicy: permissionPolicy,
      preserveHostYoloPermissions: preserveHostYoloPermissions,
      inheritPermissionPolicy: inheritPermissionPolicy,
      workspace: workspace,
      unarchiveFirst: unarchiveFirst,
      onSessionPublished: onSessionPublished,
      reservation: reservation,
      fallbackToFreshSessionOnMissing:
          sessionId != null && fallbackToFreshSessionOnMissing,
      hadConfirmedHistory: sessionId != null && hadConfirmedHistory,
      publishProvisional: publishProvisional,
      pendingHandoffContext: pendingHandoffContext,
    );
  }

  /// Opens [sessionId] on [bridgeId], which was running it when this device
  /// asked the host to start an agent for it: another device's agent, or one
  /// its restart began. One process runs a session, so this device joins
  /// that one as a reconnect to any running bridge does. The caller has let
  /// go of the slot it held for the start.
  Future<AcpSessionLaunchResult> _joinRunningSession({
    required bool Function()? cancelled,
    required int hostId,
    required _ResolvedLaunch launch,
    required String bridgeId,
    required String sessionId,
    required String cwd,
    required AcpPermissionPolicy permissionPolicy,
    required _ResolvedWorkspace workspace,
    required MonkeyMuxInstallConfirmation? confirmInstall,
    required AcpAuthenticationChooser? chooseAuthentication,
    required ValueChanged<AcpSessionKey>? onSessionPublished,
    List<AcpSessionKey> replace = const [],
  }) {
    _diagnostics.info(
      'acp.manager',
      'session_joined_running_bridge',
      fields: {'hostId': hostId, 'bridgeId': bridgeId},
    );
    final result = _reconnectSession(
      origin: launch.origin,
      restoredWindow: false,
      hostId: hostId,
      providerId: launch.providerId,
      bridgeId: bridgeId,
      acpSessionId: sessionId,
      cwd: cwd,
      confirmInstall: confirmInstall,
      chooseAuthentication: chooseAuthentication,
      launchCommandOverride: null,
      providerLabelOverride: launch.label,
      permissionPolicy: permissionPolicy,
      selectOnSuccess: true,
      knownRemoteBridge: null,
      replace: replace,
      workspace: workspace.options,
      takeOver: false,
      onSessionPublished: onSessionPublished,
      background: null,
      stillWanted: cancelled == null ? null : () => !cancelled(),
    );
    return _trackWindowReconnect(hostId, bridgeId, result);
  }

  Future<AcpSessionLaunchResult> _attachAndOpen({
    required int hostId,
    required _ResolvedLaunch launch,
    required String bridgeId,
    required String cwd,
    required String? existingSessionId,
    required MonkeyMuxInstallConfirmation? confirmInstall,
    required AcpPermissionPolicy permissionPolicy,
    required _ResolvedWorkspace workspace,
    String? restartMode,
    bool workspaceChosen = false,
    bool preserveHostYoloPermissions = false,
    bool inheritPermissionPolicy = false,
    AcpAuthenticationChooser? chooseAuthentication,
    MonkeyMuxAcpBridgeMetadata? liveBridge,
    bool selectOnSuccess = true,
    bool startedBridge = false,
    bool freshHelperAdapter = false,
    bool restoredWindow = false,
    DateTime? bridgeStartedAt,
    bool takeOver = false,
    _SessionController? replacing,
    bool loadStoredSession = false,
    bool unarchiveFirst = false,
    ValueChanged<AcpSessionKey>? onSessionPublished,
    _SlotReservation? reservation,
    ({String? value})? selectionBaseline,
    _BackgroundAttach? background,
    bool Function()? cancelled,
    bool fallbackToFreshSessionOnMissing = false,
    bool hadConfirmedHistory = false,
    bool publishProvisional = false,
    AcpPendingHandoffContext? pendingHandoffContext,
  }) async {
    final bridgeKey = AcpBridgeKey(
      host: AcpHostKey(hostId),
      bridgeId: bridgeId,
    );
    // A remembered grant is a request to select a provider mode. Keep both
    // the capability service and the published chat on Ask until the new
    // process reports Auto or Accept edits. A handoff has its own checks.
    final requestAntigravityEdits =
        launch.providerId == AcpBuiltinProviderIds.antigravity &&
        permissionPolicy == AcpPermissionPolicy.autoAcceptEdits &&
        !inheritPermissionPolicy &&
        (startedBridge || freshHelperAdapter || existingSessionId == null);
    final initialPolicy = requestAntigravityEdits
        ? AcpPermissionPolicy.ask
        : permissionPolicy;
    final sharedAttachment = _liveAttachment(bridgeKey);
    final attachment =
        sharedAttachment ??
        _BridgeAttachment(
          bridgeKey: bridgeKey,
          providerId: launch.providerId,
          session: _connector.connect(
            hostId: hostId,
            bridgeId: bridgeId,
            providerId: launch.providerId,
            takeOver: takeOver,
          ),
          capabilityServiceFactory: _capabilityServiceFactory(
            hostId: hostId,
            cwd: cwd,
            permissionPolicy: initialPolicy,
          ),
          clock: _clock,
          diagnostics: _diagnostics,
          // A fresh helper-owned bridge needs settings too, but must not
          // be stopped as an orphan if this device's attach fails.
          afterFreshInitialize: startedBridge || freshHelperAdapter
              ? _savedModelProviderApplier(
                  hostId,
                  launch.providerId,
                  cancelled: cancelled,
                  recoveryBridgeId: freshHelperAdapter ? bridgeId : null,
                  recoverySessionId: existingSessionId,
                )
              : null,
        );
    _attachments[bridgeKey.value] = attachment;

    final inheritedConfirmedHistory =
        hadConfirmedHistory ||
        (replacing != null &&
            existingSessionId != null &&
            replacing.state.key.acpSessionId == existingSessionId &&
            !replacing.canFallbackToFreshSessionOnMissing);
    final controller = _SessionController(
      manager: this,
      origin: launch.origin ?? replacing?._origin,
      attachment: attachment,
      providerLabel: launch.label,
      launchArgv: launch.argv,
      cwd: cwd,
      workspace: workspace,
      clock: _clock,
      diagnostics: _diagnostics,
      permissionPolicy: initialPolicy,
      preserveHostYoloPermissions: preserveHostYoloPermissions,
      inheritPermissionPolicy: inheritPermissionPolicy,
      // A stored session the running agent does not own yet needs the same
      // history load as one opened on a new bridge.
      freshBridge: startedBridge || loadStoredSession,
      unarchiveBeforeEstablish: unarchiveFirst,
      fallbackToFreshSessionOnMissing: fallbackToFreshSessionOnMissing,
      hadConfirmedHistory: inheritedConfirmedHistory,
      detachedTurnPollInterval: _detachedTurnPollInterval,
      openedByUser: selectOnSuccess && cancelled == null,
      initialPendingHandoffContext: pendingHandoffContext,
    ).._acquireLease(attachment);
    if (workspaceChosen ||
        (replacing != null && !workspace.setsUpLike(replacing._workspace))) {
      controller._workspaceUnsent = true;
    }
    if (sharedAttachment == null && liveBridge != null) {
      controller._openedAttachment = attachment;
    }
    if (replacing != null) {
      controller._latePictures.continueFrom(replacing._latePictures);
    }
    // Only a transport this open made is its own to pace; a shared one
    // carries other sessions.
    if (background != null &&
        sharedAttachment == null &&
        background.pace(
          () => controller.setBackgroundIngest(background: false),
        )) {
      controller.setBackgroundIngest(background: true);
    }

    final selectedKeyBeforeProvisional = _selectedKeyValue;
    // What was selected when the operation began; a later choice stands.
    final selectedAtStart = selectionBaseline == null
        ? selectedKeyBeforeProvisional
        : selectionBaseline.value;
    final replacedKeyValue = replacing?.state.key.value;
    // A recovered process can ask for approval before session/load answers.
    // Publish the new controller for those requests, but retain the previous
    // transcript until the load commits.
    final restoring =
        replacing != null &&
        (replacing.attachment.bridgeKey != bridgeKey ||
            (freshHelperAdapter &&
                launch.providerId == AcpBuiltinProviderIds.antigravity));
    String? provisionalKeyValue;
    AcpSessionKey? publishedKey;

    // Setup runs outside the queue, so the user may have chosen another
    // session meanwhile; that choice stands. A session shown early takes the
    // selection along only while it still has it.
    bool keepsSelection(String? published) {
      if (!selectOnSuccess || cancelled?.call() == true) return false;
      final selected = _selectedKeyValue;
      if (published != null && cancelled == null) return selected == published;
      return selected == null ||
          selected == selectedAtStart ||
          selected == replacedKeyValue;
    }

    void discardProvisionalController() {
      final value = provisionalKeyValue;
      if (value == null || !identical(_controllers[value], controller)) return;
      if (restoring) {
        if (_appLocked) {
          replacing._state = replacing.state.copyWith(
            detachReason: AcpDetachReason.authLock,
          );
          replacing._commitPublishedState();
        }
        _controllers[value] = replacing;
        _emit();
        return;
      }
      _controllers.remove(value);
      if (_selectedKeyValue == value) {
        final prior = selectedKeyBeforeProvisional;
        _selectedKeyValue =
            prior != null && (_controllers[prior]?.state.isLive ?? false)
            ? prior
            : null;
      }
      _emit();
    }

    // Another device holds the input. Keep the session as a read-only view
    // that offers to take over, instead of failing the open. A frozen view
    // being replaced is kept instead, with its transcript, naming the holder
    // the new attach found.
    Future<AcpSessionLaunchResult?> keepHeldController() async {
      if (cancelled?.call() == true) return null;
      if (replacing != null && !restoring) {
        final writer = controller.state.remoteWriter;
        if (writer == null) return null;
        await controller.disposeLocal(permanent: false);
        replacing.refreshRemoteWriter(
          MonkeyMuxAcpLeaseHolder(
            label: writer.label,
            lastActiveAt: writer.lastActiveAt,
            stale: false,
          ),
        );
        if (keepsSelection(null)) {
          _select(replacing.state.key.value);
        } else {
          _emit();
        }
        return AcpSessionLaunchStarted(replacing.state.key);
      }
      final value = provisionalKeyValue;
      if (!controller.isHeldElsewhere ||
          value == null ||
          !identical(_controllers[value], controller)) {
        return null;
      }
      if (restoring) {
        // The writer declined the attach before any history arrived. Keep
        // the detached transcript and update only who holds the new bridge.
        replacing._state = replacing.state.copyWith(
          transportState: controller.state.transportState,
        );
        replacing._commitPublishedState();
        _controllers[value] = replacing;
        await controller.disposeLocal(permanent: false);
      } else {
        controller._commitPublishedState();
      }
      if (keepsSelection(value)) {
        _select(value);
      } else {
        _emit();
      }
      _diagnostics.info(
        'acp.manager',
        'session_held_elsewhere',
        fields: {'hostId': hostId, 'bridgeId': bridgeId},
      );
      return AcpSessionLaunchStarted(controller.state.key);
    }

    background?.hold(controller);
    // Keep the existing selection and queued prompts until this attempt
    // has loaded its history and still owns the destination.
    if (cancelled != null) controller._dispatchHolds++;
    final opening = controller.open(
      requestAntigravityEdits: requestAntigravityEdits,
      restartMode: restartMode,
      fallbackTranscript: restoring ? replacing._timelineBuilder : null,
      cancelled: cancelled,
      background: background,
      hostId: hostId,
      providerId: launch.providerId,
      bridgeId: bridgeId,
      existingSessionId: existingSessionId,
      liveBridge: liveBridge,
      chooseAuthentication: chooseAuthentication,
    );
    // open() creates the provisional state synchronously. Reserve the
    // permission queue until all saved and recovered modes have settled,
    // before publishing that state to a user who may immediately pick Ask.
    final openFuture = launch.providerId == AcpBuiltinProviderIds.antigravity
        ? controller._permissionChanges.run(() => opening)
        : opening;
    if ((existingSessionId != null ||
            onSessionPublished != null ||
            publishProvisional) &&
        (replacing == null || restoring)) {
      // Publish the connecting state before setup finishes so the real
      // conversation shell can replace the terminal immediately. A
      // reconnect's identity is already stable, and its history rebuilds
      // atomically off-screen from its final tail. A new session is tracked
      // under a key without a session id until session/new names it; its
      // composer queues prompts meanwhile. A frozen view being replaced
      // keeps showing its transcript until the attach is ready.
      publishedKey = controller.state.key;
      provisionalKeyValue = publishedKey.value;
      controller._commitPublishedState();
      _controllers[provisionalKeyValue] = controller;
      if (selectOnSuccess && cancelled == null) {
        _select(provisionalKeyValue);
      } else {
        _emit();
      }
      // Tracked now, the session counts against the limit itself.
      reservation?.release();
      _notifyPublished(onSessionPublished, controller.state.key);
    }
    // A chat already shows a session set up on a fresh bridge; if the setup
    // fails, the chat says why and can start it again.
    void recordSetupFailure(
      AcpSessionError error,
      AcpTerminalAuthLaunch? terminalAuthentication,
    ) {
      final value = provisionalKeyValue;
      final reattachedId = existingSessionId;
      if (value == null ||
          _disposed ||
          cancelled?.call() == true ||
          // The user closed its window: nothing failed.
          _closedWindowBridges.contains(
            AcpBridgeKey(host: AcpHostKey(hostId), bridgeId: bridgeId).value,
          ) ||
          !(startedBridge ||
              (onSessionPublished != null && reattachedId != null) ||
              // A background attach the user opened shows in a chat too.
              (background?.adopted ?? false))) {
        return;
      }
      // Nothing queued during setup reached the agent: it goes back to the
      // chat's composer, to send again once the session starts.
      final queued = controller._takeQueuedPrompts();
      final returned = [
        for (final prompt in queued) _ReturnedPrompt(prompt.content),
      ];
      if (returned.isNotEmpty) {
        _returnedPrompts
          ..remove(value)
          ..[value] = returned;
        while (_returnedPrompts.length > _maxSetupFailures) {
          _returnedPrompts.remove(_returnedPrompts.keys.first);
        }
        for (var index = 0; index < queued.length; index++) {
          final entry = returned[index];
          final completer = queued[index].completer;
          if (completer.isCompleted) continue;
          completer.completeError(
            AcpPromptReturnedException(() {
              if (entry.taken) return false;
              entry.taken = true;
              return true;
            }),
          );
        }
        _returnedPromptsRevision.value++;
      }
      // A custom agent starts again only with the command its definition
      // approves now, from a folder it allows, as a new launch would.
      final builtin = isAcpAppDefinedProviderId(launch.providerId);
      final pendingUnarchive = controller.needsUnarchiveBeforeEstablish;
      final retrySessionId = controller._fellBackToFreshSession
          ? null
          : existingSessionId;
      final retryConfirmedHistory =
          retrySessionId != null && inheritedConfirmedHistory;
      final retryFallbackOnMissing =
          retrySessionId != null && fallbackToFreshSessionOnMissing;
      final retryPendingHandoff = controller.state.pendingHandoffContext;
      _setupFailures
        ..remove(value)
        ..[value] = _FailedSetup(
          failure: AcpSetupFailure(
            error: error,
            providerLabel: launch.label,
            terminalAuthentication: terminalAuthentication,
            returnedPromptCount: returned.length,
          ),
          restart: startedBridge
              ? ({
                  required chooseAuthentication,
                  required replace,
                  required onSessionPublished,
                }) => builtin
                    ? _launchResolved(
                        hostId: hostId,
                        launch: launch,
                        cwd: cwd,
                        workspace: workspace,
                        existingSessionId: retrySessionId,
                        restartMode: restartMode,
                        permissionPolicy: permissionPolicy,
                        preserveHostYoloPermissions:
                            preserveHostYoloPermissions,
                        confirmInstall: null,
                        chooseAuthentication: chooseAuthentication,
                        replace: replace,
                        unarchiveFirst: pendingUnarchive,
                        fallbackToFreshSessionOnMissing: retryFallbackOnMissing,
                        hadConfirmedHistory: retryConfirmedHistory,
                        pendingHandoffContext: retryPendingHandoff,
                        onSessionPublished: onSessionPublished,
                      )
                    : _launchProviderSession(
                        hostId: hostId,
                        origin: launch.origin,
                        providerId: launch.providerId,
                        cwd: cwd,
                        permissionPolicy: permissionPolicy,
                        preserveHostYoloPermissions:
                            preserveHostYoloPermissions,
                        replace: replace,
                        chooseAuthentication: chooseAuthentication,
                        existingSessionId: retrySessionId,
                        workspace: workspace.options,
                        unarchiveFirst: pendingUnarchive,
                        fallbackToFreshSessionOnMissing: retryFallbackOnMissing,
                        hadConfirmedHistory: retryConfirmedHistory,
                        pendingHandoffContext: retryPendingHandoff,
                        onSessionPublished: onSessionPublished,
                      )
              : ({
                  required chooseAuthentication,
                  required replace,
                  required onSessionPublished,
                }) async {
                  // Retry may outlive the failed provisional controller.
                  // Reconnect captures the connection synchronously, so
                  // validate its original workspace right before that call.
                  if (!_originCurrent(launch.origin)) {
                    return const AcpSessionLaunchFailed(
                      null,
                      AcpSessionError(
                        kind: AcpSessionErrorKind.bridgeUnavailable,
                        message: 'Reopen this chat in its original workspace.',
                      ),
                    );
                  }
                  return reconnectSession(
                    connectionId: launch.origin?.connectionId,
                    restoredWindow: restoredWindow,
                    hostId: hostId,
                    providerId: launch.providerId,
                    bridgeId: bridgeId,
                    acpSessionId: reattachedId!,
                    cwd: cwd,
                    chooseAuthentication: chooseAuthentication,
                    providerLabelOverride: launch.label,
                    autoApprovePermissions:
                        permissionPolicy == AcpPermissionPolicy.yolo,
                    permissionPolicy: permissionPolicy,
                    replace: replace,
                    workspace: workspace.options,
                    onSessionPublished: onSessionPublished,
                  );
                },
          existingSessionId: retrySessionId,
        );
      while (_setupFailures.length > _maxSetupFailures) {
        _setupFailures.remove(_setupFailures.keys.first);
      }
    }

    Future<AcpSessionLaunchResult> finishOpen() async {
      try {
        final key = await openFuture;
        if (_disposed) throw const AcpConnectionClosedException();
        if (cancelled?.call() == true) {
          throw _LaunchException(key, acpBackgroundReconnectCancelled);
        }
        final previousPublishedKey = provisionalKeyValue;
        if (previousPublishedKey != null && previousPublishedKey != key.value) {
          _recordSuccessor(previousPublishedKey, key.value);
          if (publishedKey != null) _rekey(publishedKey, key);
          if (identical(_controllers[previousPublishedKey], controller)) {
            _controllers.remove(previousPublishedKey);
          }
        }
        if (replacing != null) {
          final replacedKeyValue = replacing.state.key.value;
          if (identical(_controllers[replacedKeyValue], replacing)) {
            _controllers.remove(replacedKeyValue);
          }
        }
        // Publish the new lease before retiring the frozen one. No await
        // may separate the ownership check above from this handoff.
        _controllers[key.value] = controller;
        provisionalKeyValue = key.value;
        if (cancelled != null) controller.openedByUser = selectOnSuccess;
        if (keepsSelection(previousPublishedKey)) {
          _select(key.value);
        } else {
          _emit();
        }
        if (replacing != null) {
          await replacing.disposeLocal(permanent: false);
          if (_disposed) throw const AcpConnectionClosedException();
        }
        if (controller._backgroundIngest) {
          controller.setBackgroundIngest(background: false);
        }
        if ((background != null || restoring) && _appLocked) {
          // The app locked while this attached: it stays detached like the
          // others.
          await controller.detach(AcpDetachReason.authLock);
          return AcpSessionLaunchFailed(key, acpBackgroundReconnectCancelled);
        }
        // It has a session again: what was queued for a failed setup of it
        // runs now.
        _resolveSetupFailure(previousPublishedKey ?? key.value);
        if (background?.adopted ?? false) controller.openedByUser = true;
        if (controller.openedByUser) await _recordRecent(controller.state);
        final isReconnect =
            existingSessionId != null && !controller._fellBackToFreshSession;
        _diagnostics.info(
          'acp.manager',
          'session_open',
          fields: {
            'hostId': hostId,
            'bridgeId': bridgeId,
            'reconnect': isReconnect,
            if (bridgeStartedAt != null)
              'startMs': _clock().difference(bridgeStartedAt).inMilliseconds,
          },
        );
        if (selectOnSuccess) {
          _telemetry.sessionOpened(
            providerCategory: launch.providerId,
            isReconnect: isReconnect,
          );
        }
        return AcpSessionLaunchStarted(key);
      } on _LaunchException catch (error) {
        if (await keepHeldController() case final held?) return held;
        recordSetupFailure(error.error, error.terminalAuthentication);
        discardProvisionalController();
        await controller.disposeLocal();
        await _maybeStopOrphanBridge(
          startedBridge: startedBridge,
          hostId: hostId,
          bridgeId: bridgeId,
        );
        _telemetry.failure(category: error.error.kind.name);
        return AcpSessionLaunchFailed(
          error.key,
          error.error,
          terminalAuthentication: error.terminalAuthentication,
        );
      } on Object catch (error) {
        if (await keepHeldController() case final held?) return held;
        final mapped = _mapBridgeError(error);
        recordSetupFailure(mapped, null);
        discardProvisionalController();
        await controller.disposeLocal();
        await _maybeStopOrphanBridge(
          startedBridge: startedBridge,
          hostId: hostId,
          bridgeId: bridgeId,
        );
        _telemetry.failure(category: mapped.kind.name);
        return AcpSessionLaunchFailed(null, mapped);
      }
    }

    // The rest is the agent's setup or history load. Callers run it outside
    // the queue; operations on this bridge wait for it.
    final setup = cancelled == null
        ? finishOpen()
        : finishOpen().whenComplete(() => _releaseDispatch([controller]));
    _trackBridgeWork(bridgeKey, setup);
    return setup;
  }

  /// The shared attachment for [bridgeKey], unless its transport has ended
  /// (for example because another device took the input lease).
  _BridgeAttachment? _liveAttachment(AcpBridgeKey bridgeKey) {
    final attachment = _attachments[bridgeKey.value];
    return attachment == null || attachment.isTerminated ? null : attachment;
  }

  /// Best-effort stops a freshly started bridge that never produced a usable
  /// session, so a failed launch does not orphan the remote process.
  ///
  /// This includes authentication-required failures that remain after the
  /// launch's chooser ran. An `agent` sign-in method is completed with
  /// `authenticate` on this same bridge before the launch gives up, so any
  /// failure reaching here is final: the user declined, the method failed, or
  /// they picked a `terminal` method. A terminal login is out-of-band and the
  /// spec requires reconnecting and reinitializing afterwards, so the caller
  /// starts a fresh bridge once it succeeds. Retaining an auth-blocked bridge
  /// would leave it unreachable. The bridge is still retained when another
  /// session already uses it.
  Future<void> _maybeStopOrphanBridge({
    required bool startedBridge,
    required int hostId,
    required String bridgeId,
  }) async {
    if (!startedBridge) return;
    final bridgeKey = AcpBridgeKey(
      host: AcpHostKey(hostId),
      bridgeId: bridgeId,
    );
    final stillUsed = _controllers.values.any(
      (controller) => controller.bridgeKey == bridgeKey,
    );
    if (stillUsed) return;
    try {
      // A start by another device may have been answered with this bridge
      // since this one started it. Its agent is then that device's to keep,
      // which only the host can tell.
      final bool stopping;
      if (_connector case final AcpUnattachedBridgeStopConnector connector) {
        stopping = await connector.stopBridgeIfUnattached(hostId, bridgeId);
      } else {
        await _connector.stopBridge(hostId, bridgeId);
        stopping = true;
      }
      _diagnostics.info(
        'acp.manager',
        stopping ? 'orphan_bridge_stopped' : 'orphan_bridge_in_use',
        fields: {'hostId': hostId, 'bridgeId': bridgeId},
      );
    } on Object catch (stopError) {
      _diagnostics.warning(
        'acp.manager',
        'orphan_bridge_stop_failed',
        fields: {'hostId': hostId, 'errorType': stopError.runtimeType},
      );
    }
  }

  Future<void> _recordRecent(AcpSessionState state) async {
    String? bounded(String? value, int maxCharacters) {
      if (value == null) return null;
      return value.length <= maxCharacters
          ? value
          : value.substring(0, maxCharacters);
    }

    final workspace = _controllers[state.key.value]?._workspace;
    try {
      await _recentSessions.record(
        AcpRecentSessionRef(
          hostId: state.key.hostId,
          providerId: state.key.providerId,
          bridgeId: state.key.bridgeId,
          acpSessionId: state.key.acpSessionId,
          title: bounded(state.title, kAcpRecentTitleMaxCharacters),
          cwd: bounded(state.cwd, kAcpRecentCwdMaxCharacters),
          mcpServerIds: workspace?.mcpServerIds,
          additionalDirectories:
              workspace?.additionalDirectories ?? const <String>[],
          createdAt: state.createdAt,
          lastActivityAt: state.lastActivityAt,
          sessionUpdatedAt: state.sessionUpdatedAt,
        ),
      );
    } on Object catch (error) {
      // Recents are optional navigation metadata. A settings failure must never
      // tear down an already-running provider/session.
      _diagnostics.warning(
        'acp.manager',
        'recent_persist_failed',
        fields: {'errorType': error.runtimeType},
      );
    }
  }

  Future<void> _stopForLegacyRestart(
    AcpSessionKey key,
    AcpWindowOrigin? origin,
  ) {
    _requireCurrentOrigin(origin);
    return _stopAll(
      [key],
      waitForRemoteBridgeExit: true,
      cancelled: origin == null ? null : () => !_originCurrent(origin),
    );
  }

  Future<void> _stopAll(
    List<AcpSessionKey> requested, {
    bool stopRemoteBridges = true,
    bool waitForRemoteBridgeExit = false,
    bool Function()? cancelled,
  }) async {
    final keys = [for (final key in requested) _currentKey(key)];
    for (final key in keys) {
      _touchBridge(key.bridge);
    }
    try {
      for (final key in keys) {
        if (cancelled?.call() == true) break;
        final controller = _controllers[key.value];
        if (controller == null) continue;
        // Confirm termination before dropping local ownership. Otherwise a
        // transient SSH/control failure makes the UI report success while an
        // untracked provider keeps running and frees a concurrency slot.
        final bridgeStillUsed = _controllers.values.any(
          (other) =>
              !identical(other, controller) && other.bridgeKey == key.bridge,
        );
        if (stopRemoteBridges && !bridgeStillUsed) {
          try {
            await _connector.stopBridge(
              key.hostId,
              key.bridgeId,
              waitForExit: waitForRemoteBridgeExit,
              cancelled: cancelled,
            );
          } on Object catch (error) {
            _diagnostics.warning(
              'acp.manager',
              'bridge_stop_failed',
              fields: {'hostId': key.hostId, 'errorType': error.runtimeType},
            );
            rethrow;
          }
        }

        _controllers.remove(key.value);
        // Its bridge has gone, and with it what a copy could continue from.
        controller._savesCopies = false;
        _forgetSavedChat(key);
        // A mux close has its own confirmation. Restarts temporarily remove
        // their controller while retaining the conversation.
        if (stopRemoteBridges &&
            controller._replacementSessionId == null &&
            !_disposed) {
          _stops.add(key);
        }
        // Cancel only this session's own pending permission/write requests
        // before releasing its lease. A sibling fork keeps its own requests
        // and terminals through the shared capability service.
        try {
          await controller._cancelSubscriptions();
          final service = controller.attachment.capabilityService;
          if (service != null) {
            await Future.wait(
              [
                ...controller._childParents.keys,
                key.acpSessionId,
              ].map(service.closeSession),
            );
          }
        } finally {
          await controller.disposeLocal();
        }
        _telemetry.sessionEnded(reason: 'stopped');
      }
    } finally {
      // Sessions stopped before a later failure are already gone; publish
      // that even when the caller sees the error.
      _emit();
    }
  }

  /// Builds a lazy capability-service factory bound to [hostId] and [cwd].
  ///
  /// Resolved once per [_BridgeAttachment], immediately before its first
  /// `initialize`, so it observes whichever SSH session is active for the
  /// host at that moment (including after an SSH reconnect). The capability
  /// service is always created so `session/request_permission` is always
  /// routed and answered; when no same-host filesystem/terminal binding can
  /// be resolved, `fs/*`/`terminal/*` requests are simply declined as
  /// unavailable rather than left unanswered.
  ///
  /// Only [cwd] is allowed until a session's id is known; each session then
  /// gets its own roots, including the additional directories the agent
  /// accepted (see [_SessionController._syncAllowedRoots]).
  ///
  /// When [existingRegistry] is provided (a prior attachment's still-pending
  /// permission/write decisions, carried across a soft detach/reconnect), it
  /// is reused instead of creating an empty registry so those decisions stay
  /// visible immediately and rebind by request id once the agent replays
  /// them, rather than silently disappearing until/unless a replay arrives.
  Future<AcpClientCapabilityService> Function() _capabilityServiceFactory({
    required int hostId,
    required String cwd,
    required AcpPermissionPolicy permissionPolicy,
    AcpPendingRequestRegistry? existingRegistry,
  }) => () async {
    AcpHostCapabilityBinding? binding;
    try {
      binding = await _connector.resolveCapabilityBinding(hostId);
    } on Object catch (error) {
      _diagnostics.warning(
        'acp.manager',
        'capability_binding_failed',
        fields: {'hostId': hostId, 'errorType': error.runtimeType},
      );
      binding = null;
    }
    return AcpClientCapabilityService(
      fileSystem: binding?.fileSystem,
      terminalExecutor: binding?.terminalExecutor,
      allowedRoots: <String>[cwd],
      registry: existingRegistry ?? AcpPendingRequestRegistry(),
      permissionPolicy: permissionPolicy,
      diagnostics: _diagnostics,
    );
  };

  Future<bool> _releaseAttachment(
    _BridgeAttachment attachment, {
    bool permanent = false,
    _SessionController? holder,
  }) async {
    final closed = await attachment.release(
      permanent: permanent,
      holder: holder,
    );
    if (closed &&
        identical(_attachments[attachment.bridgeKey.value], attachment)) {
      _attachments.remove(attachment.bridgeKey.value);
    }
    return closed;
  }

  AcpConcurrencyDecision _evaluate(
    String candidateKeyValue, {
    List<AcpSessionKey> replacing = const [],
  }) => _policy.evaluate(
    currentLiveSessionKeys: {...liveSessionKeyValues, ..._reservedSlots}
      ..removeAll(replacing.map((key) => _currentKey(key).value)),
    candidateSessionKey: candidateKeyValue,
    isProUnlocked: _isProUnlocked(),
  );

  _ResolvedLaunch _withProviderLabel(
    _ResolvedLaunch launch,
    String? providerLabelOverride,
  ) {
    final label = providerLabelOverride?.trim();
    if (label == null || label.isEmpty || label == launch.label) return launch;
    return _ResolvedLaunch(
      origin: launch.origin,
      providerId: launch.providerId,
      label: label,
      argv: launch.argv,
      startsInHomeDirectory: launch.startsInHomeDirectory,
    );
  }

  Future<({AcpSessionError? error, String? value})> _resolveWorkingDirectory(
    int hostId,
    String cwd, {
    bool trustAbsolute = false,
  }) async {
    try {
      final resolved = await _connector.resolveWorkingDirectory(
        hostId,
        cwd,
        trustAbsolute: trustAbsolute,
      );
      if (resolved.trim().isEmpty) {
        throw const AcpWorkingDirectoryException();
      }
      if (cwd.trim() == '~') {
        _knownHomeDirectories[hostId] = resolved;
      }
      return (error: null, value: resolved);
    } on Object catch (error) {
      _diagnostics.warning(
        'acp.manager',
        'cwd_resolution_failed',
        fields: {'hostId': hostId, 'errorType': error.runtimeType},
      );
      return (
        error: const AcpSessionError(
          kind: AcpSessionErrorKind.bridgeUnavailable,
          message: 'The working directory is unavailable on this host.',
        ),
        value: null,
      );
    }
  }

  /// Loads the saved instructions for the folder chosen in the launch sheet.
  Future<String?> loadWorkspaceInstructions(int hostId, String cwd) async =>
      (await loadWorkspaceInstructionsEntry(hostId, cwd))?.text;

  /// Loads the saved instructions and mode for the folder chosen in the launch
  /// sheet.
  Future<AcpWorkspaceInstructions?> loadWorkspaceInstructionsEntry(
    int hostId,
    String cwd,
  ) async {
    final folder = await _resolveWorkingDirectory(hostId, cwd);
    if (folder.value == null) throw const AcpWorkingDirectoryException();
    return _workspaceInstructions?.readEntry(hostId, folder.value!);
  }

  String? _resolveLocalWorkspaceInstructionsPath(int hostId, String cwd) {
    final trusted = resolveTrustedAbsoluteAcpWorkingDirectory(cwd);
    if (trusted != null) return trusted;
    final trimmed = cwd.trim();
    final home = _knownHomeDirectories[hostId];
    if (home == null) return null;
    if (trimmed == '~') return home;
    if (trimmed.startsWith('~/')) {
      return resolveTrustedAbsoluteAcpWorkingDirectory(
        '$home/${trimmed.substring(2)}',
      );
    }
    return null;
  }

  /// Whether [cwd] on [hostId] can be resolved purely locally (absolute path or
  /// cached home directory) without contacting the remote host.
  bool canPeekWorkspaceInstructionsLocally(int hostId, String cwd) =>
      _resolveLocalWorkspaceInstructionsPath(hostId, cwd) != null;

  /// Reads the locally saved instructions entry for [hostId] and [cwd] without
  /// contacting the remote host when [cwd] can be resolved locally.
  ///
  /// Returns `null` when [cwd] cannot be resolved locally, no entry is saved,
  /// or storage cannot be read.
  Future<AcpWorkspaceInstructions?> peekSavedWorkspaceInstructionsEntry(
    int hostId,
    String cwd,
  ) async {
    final store = _workspaceInstructions;
    if (store == null) return null;
    final resolved = _resolveLocalWorkspaceInstructionsPath(hostId, cwd);
    if (resolved == null) return null;
    try {
      return await store.readEntry(hostId, resolved);
    } on Object {
      return null;
    }
  }

  /// Resolves requested workspace options into the concrete MCP server
  /// definitions and absolute additional directories for one session.
  ///
  /// A `null` server selection attaches the servers marked as defaults. Ids
  /// that no longer exist are dropped. Each additional directory is resolved
  /// like the working directory; an unresolvable one fails the launch.
  Future<({AcpSessionError? error, _ResolvedWorkspace? value})>
  _resolveWorkspace(
    int hostId, {
    required String cwd,
    required AcpSessionWorkspaceOptions? options,
    bool trustAbsolute = false,
  }) async {
    final requestedIds = options?.mcpServerIds;
    var servers = const <AcpMcpServerConfig>[];
    var serversLoaded = false;
    final service = _mcpServerService;
    if (service != null) {
      try {
        servers = await service.listServers();
        serversLoaded = true;
      } on Object catch (error) {
        _diagnostics.warning(
          'acp.manager',
          'mcp_servers_load_failed',
          fields: {'errorType': error.runtimeType},
        );
      }
    }
    final List<String>? selectedIds;
    if (requestedIds == null) {
      // Unresolvable defaults stay "unspecified" so a later reconnect can
      // still apply them rather than persisting an empty choice.
      selectedIds = serversLoaded || service == null
          ? <String>[
              for (final server in servers)
                if (server.useByDefault) server.id,
            ]
          : null;
    } else if (serversLoaded) {
      final known = {for (final server in servers) server.id};
      selectedIds = requestedIds.where(known.contains).toSet().toList();
      final missing = requestedIds.toSet().length - selectedIds.length;
      if (missing > 0) {
        _diagnostics.info(
          'acp.manager',
          'mcp_servers_missing',
          fields: {'missingCount': missing},
        );
      }
    } else {
      // Keep the persisted choice when storage is temporarily unreadable.
      selectedIds = requestedIds;
    }
    final selectedIdSet = selectedIds?.toSet() ?? const <String>{};
    final selectedServers = <AcpMcpServerConfig>[
      for (final server in servers)
        if (selectedIdSet.contains(server.id)) server,
    ].take(kAcpMaxSessionMcpServers).toList(growable: false);

    final directories = <String>[];
    for (final requested
        in options?.additionalDirectories ?? const <String>[]) {
      final trimmed = requested.trim();
      if (trimmed.isEmpty) continue;
      final resolved = await _resolveWorkingDirectory(
        hostId,
        trimmed,
        trustAbsolute: trustAbsolute,
      );
      final value = resolved.value;
      if (resolved.error != null || value == null) {
        return (
          error: const AcpSessionError(
            kind: AcpSessionErrorKind.bridgeUnavailable,
            message: 'An additional directory is unavailable on this host.',
          ),
          value: null,
        );
      }
      if (value == cwd || directories.contains(value)) continue;
      directories.add(value);
      if (directories.length >= kAcpMaxAdditionalDirectories) break;
    }
    String? instructions;
    var systemPromptMode = AcpSystemPromptMode.append;
    try {
      final edited = options?.instructions;
      final explicitMode = options?.systemPromptMode;
      if (edited != null) {
        if (edited.length > kAcpWorkspaceInstructionsMaxLength) {
          throw const FormatException(
            'Workspace instructions exceed the limit',
          );
        }
        instructions = edited.trim().isEmpty ? null : edited.trim();
        systemPromptMode = explicitMode ?? AcpSystemPromptMode.append;
        await _workspaceInstructions?.write(
          hostId,
          cwd,
          instructions,
          mode: systemPromptMode,
        );
      } else {
        final saved = await _workspaceInstructions?.readEntry(hostId, cwd);
        instructions = saved?.text;
        systemPromptMode =
            explicitMode ?? saved?.mode ?? AcpSystemPromptMode.append;
        if (explicitMode != null &&
            saved != null &&
            saved.mode != explicitMode) {
          await _workspaceInstructions?.write(
            hostId,
            cwd,
            saved.text,
            mode: explicitMode,
          );
        }
      }
    } on Object {
      return (
        error: const AcpSessionError(
          kind: AcpSessionErrorKind.protocol,
          message:
              'Could not read or save workspace instructions on this device.',
        ),
        value: null,
      );
    }
    return (
      error: null,
      value: _ResolvedWorkspace(
        instructions: instructions,
        systemPromptMode: systemPromptMode,
        mcpServerIds: selectedIds,
        mcpServers: selectedServers,
        additionalDirectories: directories,
        initialConfigOptions:
            options?.initialConfigOptions ?? const <String, Object>{},
        initialConfigModelOptionIds:
            options?.initialConfigModelOptionIds ?? const <String>{},
      ),
    );
  }

  /// The workspace choices persisted with the recent-session record for
  /// [key], or `null` when there is none.
  Future<AcpSessionWorkspaceOptions?> _recentWorkspaceFor(
    AcpSessionKey key,
  ) async {
    try {
      if (_recentBridgeMoves[key.value] case final move?) await move;
      final recents = await _recentSessions.list();
      return recents.firstWhereOrNull((recent) => recent.key == key)?.workspace;
    } on Object catch (error) {
      _diagnostics.warning(
        'acp.manager',
        'recent_workspace_load_failed',
        fields: {'errorType': error.runtimeType},
      );
      return null;
    }
  }

  Future<_LaunchOutcome> _resolveLaunch(
    String providerId, {
    AcpWindowOrigin? origin,
    AcpLaunchCommand? launchCommandOverride,
    bool startInYoloMode = false,
  }) async {
    final builtin = acpBuiltinProviderForId(providerId);
    if (builtin != null) {
      if (launchCommandOverride != null &&
          !isApprovedAcpBuiltinLaunchOverride(builtin, launchCommandOverride)) {
        return const _LaunchError(
          AcpSessionError(
            kind: AcpSessionErrorKind.unknown,
            message: 'The adapter launch command is not approved.',
          ),
        );
      }
      final command =
          launchCommandOverride ??
          applyAcpAgentLaunchSettings(
            provider: builtin,
            command: builtin.launchCommand,
            startInYoloMode: startInYoloMode,
          );
      return _ResolvedLaunch(
        origin: origin,
        providerId: builtin.id,
        label: builtin.label,
        argv: command.argv,
      );
    }
    final custom = await _customProviders?.getCustomProvider(providerId);
    if (custom == null) {
      return const _LaunchError(
        AcpSessionError(
          kind: AcpSessionErrorKind.unknown,
          message: 'Unknown ACP provider.',
        ),
      );
    }
    // A custom agent runs only the exact launch the user approved: never an
    // override, and never after its definition changed without review.
    if (launchCommandOverride != null || !custom.isCommandApproved) {
      return const _LaunchError(
        AcpSessionError(
          kind: AcpSessionErrorKind.commandNotApproved,
          message:
              'Review and approve this agent’s command in Settings › Custom '
              'agents before starting it.',
        ),
      );
    }
    return _ResolvedLaunch(
      origin: origin,
      providerId: custom.id,
      label: custom.label,
      argv: custom.launchCommand.argv,
      startsInHomeDirectory:
          custom.cwdPolicy == AcpCustomProviderCwdPolicy.homeDirectory,
    );
  }

  _SessionController _requireController(AcpSessionKey key) {
    final controller = _controllerFor(key);
    if (controller == null) {
      throw StateError('No ACP session for the requested key.');
    }
    return controller;
  }

  /// The controller tracked under [key], or under the key it was replaced
  /// by once its setup named the session.
  _SessionController? _controllerFor(AcpSessionKey key) {
    final direct = _controllers[key.value];
    if (direct != null) return direct;
    final successor = _successorKeyValues[key.value];
    return successor == null ? null : _controllers[successor];
  }

  /// The key [key]'s session is tracked under now: itself, or the key that
  /// replaced it.
  AcpSessionKey _currentKey(AcpSessionKey key) =>
      _controllerFor(key)?.state.key ?? key;

  void _recordSuccessor(String previous, String next) {
    _successorKeyValues
      ..remove(previous)
      ..[previous] = next;
    while (_successorKeyValues.length > _maxSuccessorKeys) {
      _successorKeyValues.remove(_successorKeyValues.keys.first);
    }
  }

  void _select(String? keyValue) {
    _selectedKeyValue = keyValue;
    if (keyValue != null) {
      _controllers[keyValue]?.markViewed();
    }
    _enforceGlobalTimelineMemoryBudget(exemptKeyValue: keyValue);
    _emit();
  }

  void _onControllerChanged(_SessionController controller) {
    if (!_controllers.containsValue(controller)) return;
    controller
      .._commitPublishedState()
      .._scheduleSave();
    _enforceGlobalTimelineMemoryBudget();
    _emit();
  }

  bool _enforceGlobalTimelineMemoryBudget({String? exemptKeyValue}) {
    if (_disposed || _maxDetachedTimelineBytes < 0) return false;
    final candidates = <_SessionController>[];
    var detachedBytes = 0;
    for (final controller in _controllers.values) {
      if (!controller._isDetachedForMemoryBudget(
        selectedKeyValue: _selectedKeyValue,
        exemptKeyValue: exemptKeyValue,
      )) {
        // A saved chat takes room before it is attached too.
        if (controller._savedChat != null && !controller.state.attached) {
          detachedBytes += controller.estimatedTimelineBytes;
        }
        continue;
      }
      final bytes = controller.estimatedTimelineBytes;
      detachedBytes += bytes;
      if (controller.state.timeline.entries.isNotEmpty) {
        candidates.add(controller);
      }
    }
    // What no window has asked for yet goes first, the last read before the
    // others.
    var readAheadBytes = 0;
    for (final reopened in _readAheadChats.values) {
      readAheadBytes += reopened.bytes;
    }
    while (_readAheadChats.isNotEmpty &&
        detachedBytes + readAheadBytes > _maxDetachedTimelineBytes) {
      final last = _readAheadChats.remove(_readAheadChats.keys.last)!;
      readAheadBytes -= last.bytes;
    }
    if (detachedBytes <= _maxDetachedTimelineBytes || candidates.isEmpty) {
      return false;
    }
    candidates.sort((a, b) {
      final viewed = a.lastViewedAt.compareTo(b.lastViewedAt);
      if (viewed != 0) return viewed;
      final created = a.state.createdAt.compareTo(b.state.createdAt);
      if (created != 0) return created;
      return a.state.key.value.compareTo(b.state.key.value);
    });
    var trimmedCount = 0;
    var freedBytes = 0;
    for (final controller in candidates) {
      if (detachedBytes <= _maxDetachedTimelineBytes) break;
      final before = controller.estimatedTimelineBytes;
      if (!controller._trimDetachedTimelineForMemoryBudget()) continue;
      final after = controller.estimatedTimelineBytes;
      final delta = before - after;
      if (delta > 0) {
        detachedBytes -= delta;
        freedBytes += delta;
      }
      trimmedCount += 1;
    }
    if (trimmedCount > 0) {
      _diagnostics.info(
        'acp.session',
        'detached_timeline_trimmed_for_budget',
        fields: {
          'trimmedCount': trimmedCount,
          'freedBytes': freedBytes,
          'remainingDetachedBytes': detachedBytes,
          'budgetBytes': _maxDetachedTimelineBytes,
        },
      );
      return true;
    }
    return false;
  }

  void _emit() {
    if (_disposed) return;
    final sessions =
        _controllers.values
            .map((controller) => controller.publishedState)
            .toList()
          ..sort((a, b) => a.createdAt.compareTo(b.createdAt));
    if (_selectedKeyValue != null &&
        !_controllers.containsKey(_selectedKeyValue)) {
      _selectedKeyValue = sessions.isEmpty ? null : sessions.last.key.value;
    }
    _state = AcpSessionManagerState(
      sessions: sessions,
      selectedKey: _selectedKeyValue,
    );
    if (!_stateController.isClosed) _stateController.add(_state);
  }

  Future<T> _serialize<T>(Future<T> Function() action) =>
      _mutationQueue.run(() {
        if (_disposed) throw const AcpConnectionClosedException();
        return action();
      });

  /// Runs [step] in the lifecycle queue once no session work outside the
  /// queue is running on [bridges].
  ///
  /// The queue holds only [step]'s decisions. A step that goes on to load or
  /// set up a session returns [_Continue] with that work already started:
  /// the queue moves on, and the returned future follows the work. So a slow
  /// agent never holds up an operation on another window. Waiting for a busy
  /// bridge happens outside the queue, and a step that finds new work on its
  /// bridges once inside waits again.
  Future<T> _runOnBridges<T>(
    Iterable<AcpBridgeKey> bridges,
    Future<_LaneStep<T>> Function() step,
  ) async {
    final keys = {for (final bridge in bridges) bridge.value};
    while (true) {
      await _awaitBridgeWork(keys);
      final outcome = await _serialize<_LaneStep<T>?>(
        () async => _hasBridgeWork(keys) ? null : step(),
      );
      switch (outcome) {
        case null:
          continue;
        case _Done<T>(:final value):
          return value;
        case _Continue<T>(:final pending):
          return pending;
      }
    }
  }

  /// Records [work] running on [bridge] outside the lifecycle queue.
  void _trackBridgeWork(AcpBridgeKey bridge, Future<Object?> work) {
    _touchBridge(bridge);
    final settled = work.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    final running = _bridgeWork.putIfAbsent(
      bridge.value,
      () => <Future<void>>{},
    )..add(settled);
    unawaited(
      settled.whenComplete(() {
        running.remove(settled);
        if (running.isEmpty && identical(_bridgeWork[bridge.value], running)) {
          _bridgeWork.remove(bridge.value);
        }
      }),
    );
  }

  bool _hasBridgeWork(Set<String> bridges) =>
      bridges.any(_bridgeWork.containsKey);

  Future<void> _awaitBridgeWork(Set<String> bridges) async {
    // Whatever waits for a background attach wants it done, so it loads at
    // full speed from now on.
    for (final attach in _backgroundAttaches) {
      if (bridges.contains(attach.bridge.value)) attach.hurry();
    }
    final pending = [for (final bridge in bridges) ...?_bridgeWork[bridge]];
    if (pending.isNotEmpty) await Future.wait(pending);
  }

  void _notifyPublished(
    ValueChanged<AcpSessionKey>? onSessionPublished,
    AcpSessionKey key,
  ) {
    if (onSessionPublished == null) return;
    try {
      onSessionPublished(key);
    } on Object catch (error, stackTrace) {
      // A failing listener must not take the launch down with it.
      Zone.current.handleUncaughtError(error, stackTrace);
    }
  }

  /// Stops the sessions under [keys] and their bridges.
  ///
  /// The remote stops run outside the lifecycle queue as work on those
  /// bridges, so a host that is slow to answer holds up no other window.
  /// Each session stays tracked, and counted, until its bridge has stopped.
  Future<void> _stopSessions(
    Iterable<AcpSessionKey> keys, {
    bool stopRemoteBridges = true,
    AcpWindowOrigin? launchOrigin,
    bool Function()? cancelled,
  }) {
    final requested = keys.toList(growable: false);
    if (requested.isEmpty) return Future<void>.value();
    // Resolution and queued work can both outlive the launch workspace.
    // Leave the user's current chat running if the replacement cannot start.
    _requireCurrentOrigin(launchOrigin);
    bool stopCancelled() =>
        !_originCurrent(launchOrigin) || (cancelled?.call() ?? false);
    // Nothing queued is sent once a stop is asked for, even when a setup
    // finishes first; the stop hands it back to the composer.
    final held = _holdDispatch(requested);
    return _runOnBridges<void>([for (final key in requested) key.bridge], () {
      final current = [for (final key in requested) _currentKey(key)];
      // The blocking bridge may have spent the rest of the share's
      // lifetime loading its history. Leave it alone if the user left.
      if (stopCancelled()) {
        return Future.value(const _Done<void>(null));
      }
      final stopping = _stopAll(
        current,
        stopRemoteBridges: stopRemoteBridges,
        cancelled: launchOrigin == null ? cancelled : stopCancelled,
      );
      for (final key in current) {
        _trackBridgeWork(key.bridge, stopping);
      }
      return Future.value(_Continue(stopping));
    }).whenComplete(() => _releaseDispatch(held));
  }

  /// Whether [decision] is held up by a launch still starting, which nobody
  /// can stop yet. Such a launch is waited for, then the limit checked again.
  bool _blockedByStartingLaunch(AcpConcurrencyDecision decision) =>
      decision is AcpConcurrencyRequiresChoice &&
      decision.blockingSessionKeys.any(_reservedSlots.contains);

  /// Completes the next time a reserved slot is released.
  Future<void> _reservationsChanged() =>
      (_reservationChange ??= Completer<void>()).future;

  /// Takes a concurrency slot for a launch whose session is not tracked yet.
  _SlotReservation _reserveSlot() {
    final value = '\u0000reserved:${_nextReservation++}';
    _reservedSlots.add(value);
    return _SlotReservation(this, value);
  }

  AcpSessionError _mapBridgeError(Object error) {
    if (error is AcpProviderSupportUnavailable) {
      return AcpSessionError(
        kind: error.probeFailed
            ? AcpSessionErrorKind.transport
            : AcpSessionErrorKind.unsupportedCapability,
        message: error.message,
        retryable: error.probeFailed,
      );
    }
    if (error is MonkeyMuxInstallConfirmationRequiredException) {
      return const AcpSessionError(
        kind: AcpSessionErrorKind.bridgeUnavailable,
        message: 'MonkeyMux needs to be installed or updated on this host.',
      );
    }
    if (error is MonkeyMuxInstallDeclinedException) {
      return const AcpSessionError(
        kind: AcpSessionErrorKind.bridgeUnavailable,
        message: 'MonkeyMux installation was canceled.',
      );
    }
    if (error is MonkeyMuxHelperBlockedException) {
      return AcpSessionError(
        kind: AcpSessionErrorKind.bridgeUnavailable,
        message: error.message,
      );
    }
    if (error is MonkeyMuxInstallException) {
      return const AcpSessionError(
        kind: AcpSessionErrorKind.bridgeUnavailable,
        message: 'MonkeyMux could not be prepared on this host.',
      );
    }
    if (error is MonkeyMuxAcpBridgeException) {
      return AcpSessionError(
        kind: switch (error.kind) {
          MonkeyMuxAcpBridgeErrorKind.helperUnavailable ||
          MonkeyMuxAcpBridgeErrorKind.helperProcess ||
          MonkeyMuxAcpBridgeErrorKind.invalidMetadata ||
          MonkeyMuxAcpBridgeErrorKind.unsupportedVersion =>
            AcpSessionErrorKind.bridgeUnavailable,
          MonkeyMuxAcpBridgeErrorKind.keychainLocked =>
            AcpSessionErrorKind.keychainLocked,
          MonkeyMuxAcpBridgeErrorKind.providerExited =>
            AcpSessionErrorKind.providerExited,
          MonkeyMuxAcpBridgeErrorKind.stopTimeout =>
            AcpSessionErrorKind.timeout,
          MonkeyMuxAcpBridgeErrorKind.replayOverflow ||
          MonkeyMuxAcpBridgeErrorKind.sequenceGap ||
          MonkeyMuxAcpBridgeErrorKind.sshChannel ||
          MonkeyMuxAcpBridgeErrorKind.nonWriter ||
          MonkeyMuxAcpBridgeErrorKind.frameTooLarge ||
          MonkeyMuxAcpBridgeErrorKind.invalidFrame ||
          MonkeyMuxAcpBridgeErrorKind.closed => AcpSessionErrorKind.transport,
          MonkeyMuxAcpBridgeErrorKind.providerUnavailable =>
            AcpSessionErrorKind.providerExited,
          MonkeyMuxAcpBridgeErrorKind.invalidBridgeId ||
          MonkeyMuxAcpBridgeErrorKind.invalidLaunch ||
          MonkeyMuxAcpBridgeErrorKind.startRefused =>
            AcpSessionErrorKind.bridgeUnavailable,
        },
        retryable: switch (error.kind) {
          MonkeyMuxAcpBridgeErrorKind.stopTimeout ||
          MonkeyMuxAcpBridgeErrorKind.sshChannel ||
          MonkeyMuxAcpBridgeErrorKind.closed => true,
          MonkeyMuxAcpBridgeErrorKind.startRefused =>
            error.startRefusal == MonkeyMuxAcpStartRefusal.sessionBusy ||
                error.startRefusal == MonkeyMuxAcpStartRefusal.providerStart ||
                error.startRefusal == MonkeyMuxAcpStartRefusal.bridgeTimeout,
          _ => false,
        },
        message: switch (error.kind) {
          // The host is reachable and MonkeyMux runs: say what it refused.
          MonkeyMuxAcpBridgeErrorKind.startRefused =>
            switch (error.startRefusal) {
              MonkeyMuxAcpStartRefusal.workingDirectory =>
                'The folder this agent would start in is not on the host. '
                    'It may have been moved or deleted.',
              MonkeyMuxAcpStartRefusal.launchRejected =>
                'The host rejected the command that starts this agent.',
              MonkeyMuxAcpStartRefusal.providerStart =>
                'The agent did not start on the host. Try again.',
              MonkeyMuxAcpStartRefusal.bridgeTimeout =>
                'The host took too long to start the agent bridge. Try again.',
              MonkeyMuxAcpStartRefusal.windowCreate =>
                'The host could not open a window for the agent.',
              MonkeyMuxAcpStartRefusal.sessionBusy =>
                'This chat is still starting on another device. '
                    'Try again in a moment.',
              MonkeyMuxAcpStartRefusal.other ||
              null => 'MonkeyMux on this host refused to start the agent.',
            },
          MonkeyMuxAcpBridgeErrorKind.invalidMetadata ||
          MonkeyMuxAcpBridgeErrorKind.unsupportedVersion => 'MonkeyMux needs to be updated on this host. Reconnect and try again.',
          MonkeyMuxAcpBridgeErrorKind.invalidLaunch =>
            'The agent launch configuration was rejected.',
          MonkeyMuxAcpBridgeErrorKind.invalidBridgeId =>
            'The saved native agent session is no longer available.',
          MonkeyMuxAcpBridgeErrorKind.keychainLocked =>
            'Unlock the Mac login keychain to start this agent.',
          MonkeyMuxAcpBridgeErrorKind.providerExited ||
          MonkeyMuxAcpBridgeErrorKind.providerUnavailable =>
            'The native agent process exited.',
          MonkeyMuxAcpBridgeErrorKind.stopTimeout =>
            'The previous agent process did not finish stopping in time. '
                'Try again in a moment.',
          MonkeyMuxAcpBridgeErrorKind.helperUnavailable ||
          MonkeyMuxAcpBridgeErrorKind.helperProcess => 'MonkeyMux could not start the native agent bridge. Reconnect and try again.',
          _ => 'The native agent connection was interrupted.',
        },
      );
    }
    return const AcpSessionError(
      kind: AcpSessionErrorKind.unknown,
      message: 'Failed to start the agent session.',
    );
  }
}

typedef _SetupRestart = Future<AcpSessionLaunchResult> Function({
  required AcpAuthenticationChooser? chooseAuthentication,
  required List<AcpSessionKey> replace,
  required ValueChanged<AcpSessionKey>? onSessionPublished,
});

/// A failed setup and how to start it again.
final class _FailedSetup {
  _FailedSetup({
    required this.failure,
    required this.restart,
    required this.existingSessionId,
  });

  final AcpSetupFailure failure;
  final _SetupRestart restart;
  final String? existingSessionId;
  bool retrying = false;
}

/// What a lifecycle-queue step decided: a result now, or work it started
/// that runs on outside the queue.
sealed class _LaneStep<T> {
  const _LaneStep();
}

final class _Done<T> extends _LaneStep<T> {
  const _Done(this.value);

  final T value;
}

final class _Continue<T> extends _LaneStep<T> {
  const _Continue(this.pending);

  final Future<T> pending;
}

/// A concurrency slot held for a launch until its session is tracked.
final class _SlotReservation {
  _SlotReservation(this._manager, this._value);

  final AcpSessionManager _manager;
  final String _value;

  void release() {
    if (!_manager._reservedSlots.remove(_value)) return;
    final change = _manager._reservationChange;
    _manager._reservationChange = null;
    change?.complete();
  }
}

/// One background reconnect, from its call until it returns.
///
/// Its history load runs as work on its bridge like any other, so it holds up
/// nothing else. It is paced to leave the UI room until anything waits for
/// it ([hurry]): the user opening its window ([adopt]), another request for
/// its bridge, or the app lock.
final class _BackgroundAttach {
  _BackgroundAttach(
    this.bridge, {
    required this.sessionId,
    required this.verifyResume,
    required this.stillWanted,
  });

  final String sessionId;
  final Future<bool> Function()? verifyResume;
  final bool Function()? stillWanted;
  bool get userInitiated => verifyResume != null;
  final held = <_SessionController>[];
  AcpDetachReason? priorDetachReason;

  void hold(_SessionController controller, {AcpDetachReason? priorReason}) {
    if (!userInitiated) return;
    priorDetachReason = priorReason;
    controller._dispatchHolds++;
    held.add(controller);
  }

  Future<bool> confirm() async {
    if (_adopted) return true;
    if (!(stillWanted?.call() ?? true)) return false;
    try {
      final valid = await verifyResume!();
      return _adopted || (valid && (stillWanted?.call() ?? true));
    } on Object {
      // No target proof is a failed handoff, even on a transport error.
      return _adopted;
    }
  }

  /// The bridge this reconnect attaches to.
  final AcpBridgeKey bridge;

  var _adopted = false;
  void Function()? _liftPacing;

  /// Whether the user opened the window while it attached.
  bool get adopted => _adopted;

  /// Whether to pace the history load starting now. If so, [lift] ends the
  /// pacing once anything waits for the load.
  bool pace(void Function() lift) {
    if (_adopted || userInitiated) return false;
    _liftPacing = lift;
    return true;
  }

  /// Lets the load in progress, if any, run at full speed.
  void hurry() {
    final lift = _liftPacing;
    _liftPacing = null;
    lift?.call();
  }

  void adopt() {
    _adopted = true;
    hurry();
  }
}

/// A reference-counted attachment to one remote bridge (one writer client).
///
/// Multiple sessions (for example, an original and its fork) can share a single
/// attachment. Its underlying client, JSON-RPC connection, and transport are
/// released only when the last leaseholder releases it. Release is guarded so
/// the reference count can never go negative and the transport is closed at
/// most once.
class _BridgeAttachment {
  _BridgeAttachment({
    required this.bridgeKey,
    required this.providerId,
    required AcpBridgeSession session,
    required Future<AcpClientCapabilityService> Function()
    capabilityServiceFactory,
    DateTime Function() clock = DateTime.now,
    AcpInitializeResult? initialization,
    AcpClientCapabilityService? capabilityService,
    DiagnosticsLogger? diagnostics,
    Future<int> Function(AcpClient client)? afterFreshInitialize,
  }) : _session = session,
       _capabilityServiceFactory = capabilityServiceFactory,
       _initialization = initialization,
       _capabilityService = capabilityService,
       _afterFreshInitialize = afterFreshInitialize,
       sessionPageCache = AcpSessionPageCache(clock: clock),
       authStatus = AcpAuthStatusTracker(
         session.client,
         transportStates: session.transportStates,
         diagnostics: diagnostics,
       ),
       quota = AcpQuotaTracker(
         session.client,
         transportStates: session.transportStates,
         diagnostics: diagnostics,
         clock: clock,
       ) {
    _backgroundWork = AcpBackgroundWorkTracker(
      clock: clock,
      onExpired: _notifyBackgroundWorkChanged,
    );
    if (session.client.latestBackgroundWorkSnapshot case final snapshot?) {
      _backgroundWork.replaceSnapshot(snapshot);
    }
    _backgroundSnapshotsSub = session.client.backgroundWorkSnapshots.listen(
      _onBackgroundWorkSnapshot,
    );
    _backgroundUpdatesSub = session.client.updates.listen(_onBackgroundUpdate);
    _backgroundTransportSub = session.transportStates.listen(
      _onBackgroundTransportState,
    );
  }

  /// The attachment of a chat shown from its saved copy, which has none until
  /// it reattaches.
  factory _BridgeAttachment.closed(AcpSessionKey key) {
    final client = AcpClient(
      AcpJsonRpcConnection(transport: const _ClosedTransport()),
    );
    final attachment = _BridgeAttachment(
      bridgeKey: key.bridge,
      providerId: key.providerId,
      session: AcpBridgeSession(
        client: client,
        readStatus: () async => throw const AcpConnectionClosedException(),
        transportStates: const Stream.empty(),
        transportErrors: const Stream.empty(),
        onClose: client.close,
      ),
      capabilityServiceFactory: () async =>
          throw const AcpConnectionClosedException(),
    );
    unawaited(attachment.forceClose());
    return attachment;
  }

  static const int _maxMcpUiEventOwners = 512;
  static const int _maxTrackedChildParents = 512;

  final AcpBridgeKey bridgeKey;
  final String providerId;
  final AcpBridgeSession _session;
  final Future<AcpClientCapabilityService> Function() _capabilityServiceFactory;

  /// Client-side pagination cache for oversized `session/list` responses.
  final AcpSessionPageCache sessionPageCache;

  /// The connection's sign-in state, shared by every session on it.
  final AcpAuthStatusTracker authStatus;

  /// The usage limits of the connection's account, shared the same way.
  final AcpQuotaTracker quota;

  late final AcpBackgroundWorkTracker _backgroundWork;
  final _backgroundWorkChanges = StreamController<void>.broadcast(sync: true);
  final LinkedHashMap<String, String> _childParents =
      LinkedHashMap<String, String>();
  StreamSubscription<AcpBackgroundWorkSnapshot>? _backgroundSnapshotsSub;
  StreamSubscription<AcpSessionNotification>? _backgroundUpdatesSub;
  StreamSubscription<MonkeyMuxAcpTransportState>? _backgroundTransportSub;
  MonkeyMuxAcpTransportState? _latestTransportState;

  /// Latest transport state observed on this shared attachment, if any.
  MonkeyMuxAcpTransportState? get latestTransportState => _latestTransportState;

  /// Fires whenever attachment-scoped live background commands or watches
  /// change (from a bridge snapshot, live tool update, expiry, or disconnect).
  Stream<void> get backgroundWorkChanges => _backgroundWorkChanges.stream;

  /// Projects the attachment's wire-order reconciled background commands and
  /// watches for one session tree, combined with that session's [agentTurn].
  AcpBackgroundWork backgroundWorkFor({
    required bool Function(String sessionId) ownsSession,
    required String? Function(String sessionId) scopeFor,
    required bool agentTurn,
  }) => _backgroundWork.project(
    ownsSession: ownsSession,
    scopeFor: scopeFor,
    agentTurn: agentTurn,
  );

  void _notifyBackgroundWorkChanged() {
    if (!_backgroundWorkChanges.isClosed) {
      _backgroundWorkChanges.add(null);
    }
  }

  String _rootSessionOf(String sessionId) {
    var current = sessionId;
    final visited = <String>{};
    while (visited.add(current)) {
      final parent = _childParents[current];
      if (parent == null) break;
      current = parent;
    }
    return current;
  }

  void _onBackgroundWorkSnapshot(AcpBackgroundWorkSnapshot snapshot) {
    if (_backgroundWork.replaceSnapshot(snapshot)) {
      _notifyBackgroundWorkChanged();
    }
  }

  void _onBackgroundUpdate(AcpSessionNotification notification) {
    if (notification.update case AcpActivityUpdate(
      kind: 'subagent_update',
      :final fields,
    )) {
      final child = AcpJson.identifier(fields, 'sessionId');
      if (child != null && child != notification.sessionId) {
        _childParents.remove(child);
        _childParents[child] = notification.sessionId;
        while (_childParents.length > _maxTrackedChildParents) {
          _childParents.remove(_childParents.keys.first);
        }
      }
      return;
    }
    if (notification.isReplay) return;
    final update = notification.update;
    // A display terminal's exit (or a cleared one) is the only end some agents
    // report for a command they run in the background, and a content chunk
    // can attach that terminal to its call.
    if (update is! AcpToolCallUpdate &&
        !(update is AcpTerminalUpdate && update.hasExitStatus) &&
        !(update is AcpToolCallContentChunkUpdate &&
            update.content is AcpToolTerminal)) {
      return;
    }
    final sessionId = notification.sessionId;
    final root = _rootSessionOf(sessionId);
    if (client.connection.isLoadingSession(sessionId) ||
        (root != sessionId && client.connection.isLoadingSession(root))) {
      return;
    }
    if (_backgroundWork.observe(
      scope: sessionId,
      sessionId: sessionId,
      update: update,
      promptOpen: true,
      sameScope: (other) => _rootSessionOf(other) == root,
    )) {
      _notifyBackgroundWorkChanged();
    }
  }

  void _onBackgroundTransportState(MonkeyMuxAcpTransportState state) {
    _latestTransportState = state;
    if (state.status != MonkeyMuxAcpTransportStatus.connected &&
        state.status != MonkeyMuxAcpTransportStatus.connecting &&
        _backgroundWork.reset()) {
      _notifyBackgroundWorkChanged();
    }
  }

  /// Sends saved model provider settings to a process initialized here for
  /// the first time, returning how many it refused.
  final Future<int> Function(AcpClient client)? _afterFreshInitialize;

  /// Saved model provider settings the agent process did not take.
  int failedModelProviderCount = 0;
  final LinkedHashMap<String, String> _mcpUiEventOwners =
      LinkedHashMap<String, String>();
  int _refCount = 0;
  AcpInitializeResult? _initialization;
  Future<AcpInitializeResult>? _initializeFuture;
  Future<void>? _closeFuture;
  AcpClientCapabilityService? _capabilityService;
  var _terminated = false;

  String? mcpUiEventOwner(String eventId) => _mcpUiEventOwners[eventId];

  void bindMcpUiEventOwner(String eventId, String controllerKeyValue) {
    if (_mcpUiEventOwners[eventId] == controllerKeyValue) return;
    _mcpUiEventOwners.remove(eventId);
    _mcpUiEventOwners[eventId] = controllerKeyValue;
    while (_mcpUiEventOwners.length > _maxMcpUiEventOwners) {
      _mcpUiEventOwners.remove(_mcpUiEventOwners.keys.first);
    }
  }

  AcpClient get client => _session.client;
  Stream<AcpSessionNotification> get notifications => client.updates;
  Stream<McpUiToolEvent> get mcpUiToolEvents => client.mcpUiToolEvents;
  Stream<MonkeyMuxAcpTransportState> get transportStates =>
      _session.transportStates;
  Stream<MonkeyMuxAcpBridgeException> get transportErrors =>
      _session.transportErrors;
  Stream<Uri> get authBrowserUrls => _session.authBrowserUrls;
  AcpInitializeResult? get initialization => _initialization;
  bool get skippedHistoricalReplay => _session.skippedHistoricalReplay;
  bool deliveredWholeConversation(String sessionId) =>
      _session.deliveredWholeConversation(sessionId);
  bool leftEarlierMessages(String sessionId) =>
      _session.leftEarlierMessages(sessionId);
  bool agentHasOpen(String sessionId) => _session.agentHasOpen(sessionId);
  int replayedBytes(String sessionId) => _session.replayedBytes(sessionId);
  MonkeyMuxAcpBridgeMetadata? get handshakeMetadata =>
      _session.handshakeMetadata;
  bool get supportsAgentHandoff => _session.supportsAgentHandoff;
  bool get sharesAttach => _session.sharesAttach;
  bool get supportsPrivateAuthUrlPolling =>
      _session.supportsPrivateAuthUrlPolling;
  bool get isTransportConnected => _session.isTransportConnected;
  int get lastDeliveredSequence => _session.lastDeliveredSequence;
  bool reconnectNow({bool resetAttempts = false}) =>
      _session.reconnectNow(resetAttempts: resetAttempts);
  Future<void> waitForReplay() async {
    await _session.waitForReplay();
    _capabilityService?.takeOverWaitingRequests();
  }

  Completer<void>? _readingStatus;

  Future<MonkeyMuxAcpBridgeMetadata> readStatus({bool fresh = false}) async {
    // The wire coalesces status requests. A snapshot requested before a
    // new turn began may already say idle. Let that read settle before
    // asking whether a newly observed prompt has finished.
    final previous = _readingStatus;
    if (fresh && previous != null) await previous.future;
    final reading = _readingStatus = Completer<void>();
    try {
      return await _session.readStatus();
    } finally {
      if (identical(_readingStatus, reading)) _readingStatus = null;
      reading.complete();
    }
  }

  AcpInputDelivery promptDelivery(String sessionId, {Object? requestId}) =>
      _session.promptDelivery(sessionId, requestId: requestId);

  /// The capability service bound to this attachment's client, or `null` when
  /// no same-host filesystem/terminal binding was available at initialize
  /// time (the ACP session still works; fs/terminal requests are declined).
  AcpClientCapabilityService? get capabilityService => _capabilityService;

  /// Whether the underlying transport has terminally failed or been closed and
  /// this attachment must be replaced rather than reused on reconnect.
  bool get isTerminated => _terminated || _closeFuture != null;

  /// Marks the transport as terminally unusable without releasing a lease, so
  /// the next reconnect replaces it. Idempotent.
  void markTerminated() => _terminated = true;

  void retain() => _refCount++;

  // The session each controller leasing this attachment has open.
  final _openSessions = <_SessionController, String>{};

  /// Whether a chat this device has open on this attachment shows requests
  /// about [sessionId]. A chat that was detached does not, even while another
  /// chat keeps the connection.
  bool hasChatFor(String sessionId) =>
      _openSessions.keys.any((chat) => chat._showsRequestsFor(sessionId));

  /// Fallback policy for a session on a non-shared bridge that does not yet
  /// have an explicit entry in [AcpClientCapabilityService], reflecting the
  /// live open chat's current permission policy rather than the bridge's
  /// initial launch policy.
  AcpPermissionPolicy? fallbackPermissionPolicyFor(String sessionId) {
    if (_openSessions.isEmpty) return AcpPermissionPolicy.ask;
    for (final chat in _openSessions.keys) {
      if (chat._ownsSession(sessionId)) {
        return sessionId == chat._key.acpSessionId
            ? chat._permissionPolicy
            : chat._effectiveChildPermissionPolicy(sessionId);
      }
    }
    AcpPermissionPolicy? shared;
    for (final chat in _openSessions.keys) {
      final policy = chat._permissionPolicy;
      if (shared == null) {
        shared = policy;
      } else if (shared != policy) {
        return AcpPermissionPolicy.ask;
      }
    }
    return shared ?? AcpPermissionPolicy.ask;
  }

  /// Records that [holder], a controller leasing this attachment, has
  /// [sessionId] open, or with `null` that it has none, and tells the bridge
  /// what this device now has open.
  ///
  /// A bridge other devices share gives the agent's request about one chat to
  /// a device that has that chat open. It cannot tell from what this device
  /// sends the agent: joining a chat whose turn is running sends nothing, and
  /// neither does closing a chat.
  void setOpenSession(_SessionController holder, String? sessionId) {
    if (sessionId == null || sessionId.isEmpty) {
      if (_openSessions.remove(holder) == null) return;
    } else {
      if (_openSessions[holder] == sessionId) return;
      _openSessions[holder] = sessionId;
    }
    _session.setOpenSessions(_openSessions.values.toSet());
  }

  /// Whether the bridge keeps each session's queue of prompts and sends from
  /// it, so every device sharing a chat shows and can change the same queue.
  bool get sharesQueue => _session.sharesQueue;

  /// Sends the bridge one change to a session's queue, and returns whether
  /// it was written.
  bool sendQueueOp(AcpJsonMap op) => _session.sendQueueOp(op);

  /// Whether [requestHistory] brings any part of a conversation.
  bool get pagesHistory => _session.pagesHistory;

  /// Whether [requestHistory] also brings what a rewind left.
  bool get sendsRewoundHistory => _session.sendsRewoundHistory;

  /// Whether [requestHistory] also brings the pictures left out of what came
  /// with the attach and of pages.
  bool get sendsLatePictures => _session.sendsLatePictures;

  /// Asks the bridge for a part of a conversation.
  Future<String> requestHistory(AcpJsonMap request) =>
      _session.requestHistory(request);

  /// Releases one lease, [holder]'s when given. Returns `true` only when this
  /// call dropped the last lease and closed the transport. Never decrements
  /// below zero and never closes the transport more than once.
  ///
  /// [permanent] distinguishes a temporary local detach (the remote bridge
  /// stays alive and pending permissions/writes must survive to be replayed
  /// on the next reconnect) from a genuinely final teardown such as an
  /// explicit stop or app disposal, where outstanding requests are cancelled
  /// because no one will ever answer them.
  Future<bool> release({
    bool permanent = false,
    _SessionController? holder,
  }) async {
    if (_refCount <= 0) return false;
    _refCount--;
    if (_refCount > 0) {
      if (holder != null) setOpenSession(holder, null);
      return false;
    }
    // Closing the connection takes this device off the bridge, which is told
    // what the device has open when it next attaches. Until then the bridge
    // keeps what it knew, with the device's place among those in each chat.
    _openSessions.clear();
    await _close(permanent: permanent);
    return true;
  }

  Future<void> forceClose() async {
    _refCount = 0;
    await _close(permanent: true);
  }

  /// Takes in this attachment's output as background work, or at full speed.
  void setBackgroundIngest({required bool background}) =>
      _session.setBackgroundIngest(background: background);

  /// See [AcpBridgeSession.beginHistoryLoad].
  AcpHistoryLoadStarter? get beginHistoryLoad => _session.beginHistoryLoad;

  Future<void> _close({required bool permanent}) =>
      _closeFuture ??= _performClose(permanent: permanent);

  Future<void> _performClose({required bool permanent}) async {
    if (permanent) {
      // Fully destroys session-owned terminals and pending requests: once
      // the last session leasing this bridge attachment releases it for
      // good, there is no one left to answer them.
      await _capabilityService?.close();
    } else {
      // Only stops routing new server requests locally; the registry (and
      // any pending permissions/writes) survives so the next reconnect can
      // rebind and replay them without duplicating or auto-answering them.
      await _capabilityService?.detach();
    }
    await _backgroundSnapshotsSub?.cancel();
    await _backgroundUpdatesSub?.cancel();
    await _backgroundTransportSub?.cancel();
    _backgroundWork.dispose();
    await _backgroundWorkChanges.close();
    await authStatus.close();
    await quota.close();
    await _session.close();
  }

  Future<AcpInitializeResult> ensureInitialized() =>
      _initializeFuture ??= _doInitialize();

  Future<AcpInitializeResult> _doInitialize() async {
    final service = (_capabilityService ??= await _capabilityServiceFactory())
      // Read on each request: the bridge says whether it shares in its
      // hello, and a service kept from an earlier attachment follows this
      // one.
      ..sharesBridge = (() => _session.sharesAttach)
      ..hasChatFor = hasChatFor
      ..fallbackPermissionPolicy = fallbackPermissionPolicyFor;
    // Register every already-open chat's permission policies and allowed roots
    // before attaching to client.serverRequests, so pending permissions or
    // writes replayed during attach are evaluated with the session's policy
    // instead of falling back to Ask on a shared bridge.
    for (final chat in _openSessions.keys.toList(growable: false)) {
      chat
        .._syncPermissionPolicies(service)
        .._syncAllowedRoots(service);
    }
    final retainedInitialization = _initialization;
    if (retainedInitialization != null) {
      service.attach(client);
      client.restoreInitialization(retainedInitialization);
      return retainedInitialization;
    }
    final extraCapabilitiesMeta = isAcpCopilotProvider(providerId: providerId)
        ? acpCopilotInitializeMetaExtras()
        : const <String, Object?>{};
    final result = await service.initialize(
      client,
      extraCapabilitiesMeta: extraCapabilitiesMeta,
    );
    _initialization = result;
    // Provider settings must reach the agent before session/new or load.
    final applySaved = _afterFreshInitialize;
    if (applySaved != null) failedModelProviderCount = await applySaved(client);
    return result;
  }
}

final class _ClosedTransport implements AcpTransport {
  const _ClosedTransport();

  @override
  Stream<List<int>> get incoming => const Stream.empty();

  @override
  Future<void> write(List<int> bytes) async =>
      throw const AcpTransportClosedException();

  @override
  Future<void> close() async {}
}

/// Thrown when a chat cannot go on from its saved copy, because its bridge no
/// longer has all that came after it.
final class _OutdatedCopyException implements Exception {
  const _OutdatedCopyException();
}

/// Maximum number of submitted prompts retained while another turn runs.
const acpPromptQueueMaxCount = 16;

/// Maximum encoded bytes retained across queued prompts for one session.
const acpPromptQueueMaxBytes = acpJsonRpcDefaultMaxFrameBytes;

/// Raised when a session's bounded local steering queue is full.
class AcpPromptQueueFullException implements Exception {
  /// Creates a queue-full failure.
  const AcpPromptQueueFullException();

  @override
  String toString() => 'The agent prompt queue is full.';
}

/// Raised for a prompt that never reached the agent: it was still queued
/// when the session closed, or its request was never written. Sending it
/// again cannot repeat anything.
class AcpPromptNotSentException implements Exception {
  /// Creates a not-sent failure.
  const AcpPromptNotSentException();

  @override
  String toString() => 'The prompt was not sent.';
}

/// Raised for a queued prompt that the user explicitly cancelled before it was
/// sent. It never reached the agent and must not be restored as a send failure.
class AcpQueuedPromptCancelledException implements Exception {
  /// Creates a cancelled queued-prompt outcome.
  const AcpQueuedPromptCancelledException();

  @override
  String toString() => 'The queued prompt was cancelled.';
}

/// Raised when a chat closes while one of its prompts waits in the bridge's
/// queue. The bridge still sends the prompt, so it must not be restored as a
/// send failure.
class AcpPromptStaysQueuedException implements Exception {
  /// Creates a stays-queued outcome.
  const AcpPromptStaysQueuedException();

  @override
  String toString() => 'The prompt stays queued on the host.';
}

/// A session shown before its setup named it, and the key it continues
/// under now that it has an id.
typedef AcpSessionRekey = ({AcpSessionKey from, AcpSessionKey to});

/// Raised for a prompt queued while its session was being set up, when that
/// setup failed. It never reached the agent.
///
/// The composer that sent it calls [claim] and puts it back in its draft,
/// attachments and all. One nobody claims, such as a launch's first prompt,
/// its chat puts back as text ([AcpSessionManager.takeReturnedPrompts]).
class AcpPromptReturnedException implements Exception {
  /// Creates a returned-prompt outcome.
  AcpPromptReturnedException(this._claim);

  final bool Function() _claim;

  /// Takes the prompt back. False when the chat already took it.
  bool claim() => _claim();

  @override
  String toString() => 'The prompt went back to the composer.';
}

/// A prompt handed back by a failed setup, until a composer or chat takes it.
final class _ReturnedPrompt {
  _ReturnedPrompt(this.content);

  final List<AcpContentBlock> content;
  bool taken = false;
}

/// Raised when the agent fails a prompt after it had started on it: tool
/// calls or reply text arrived before the error, so running the prompt again
/// may repeat what it already did.
class AcpPromptFailedMidTurnException implements Exception {
  /// Wraps the agent's [cause].
  const AcpPromptFailedMidTurnException(this.cause);

  /// The error the agent answered with.
  final Object cause;

  @override
  String toString() => 'The agent failed the prompt after starting it.';
}

const Set<String> _kKnownAntigravityAgentNames = <String>{
  'antigravity',
  'antigravity acp server',
  'antigravity-acp',
  'antigravity-cli',
  'google-antigravity',
  'google antigravity',
  'agy',
};

bool _isAcpAntigravityProvider({
  String? providerId,
  AcpImplementation? agentInfo,
}) {
  if (providerId == AcpBuiltinProviderIds.antigravity) return true;
  final name = agentInfo?.name.trim().toLowerCase() ?? '';
  return _kKnownAntigravityAgentNames.contains(name);
}

bool _supportsConcurrentV1PromptSteer({
  String? providerId,
  AcpImplementation? agentInfo,
}) =>
    isAcpCopilotProvider(providerId: providerId, agentInfo: agentInfo) ||
    _isAcpAntigravityProvider(providerId: providerId, agentInfo: agentInfo);

/// Where a prompt a chat shows as queued waits.
enum _QueueHome {
  /// On this device, which sends it itself or has yet to queue it in the
  /// bridge.
  local,

  /// On its way to the bridge's queue, which has yet to say it has it.
  adding,

  /// In the bridge's queue. The bridge sends it.
  bridge,

  /// Taken back out of the bridge's queue, to steer the running turn with.
  taken,
}

class _QueuedAcpPrompt {
  _QueuedAcpPrompt({
    required this.content,
    required this.localMessageId,
    required this.idempotencyKey,
    required this.encodedBytes,
    this.sharedId,
    this.home = _QueueHome.local,
  });

  List<AcpContentBlock> content;
  final String localMessageId;
  String idempotencyKey;
  int encodedBytes;
  final Completer<AcpPromptResult> completer = Completer<AcpPromptResult>();

  /// Names the prompt in the bridge's queue, once it has been sent there.
  /// It keeps the name in another bridge's queue, so two devices that each
  /// queue it again after the agent restarts queue it once.
  String? sharedId;
  _QueueHome home;

  /// Whether another device's user is editing it.
  bool heldElsewhere = false;

  /// Whether this client's edit is on its way to the bridge.
  bool replacing = false;

  /// Whether the bridge refused to hold it for this client's edit.
  bool holdRefused = false;

  bool get inBridgeQueue =>
      home == _QueueHome.adding || home == _QueueHome.bridge;
}

/// A change to the bridge's queue that the bridge has yet to answer.
class _PendingQueueOp {
  _PendingQueueOp(this.message, this.queued, {this.taken});

  final AcpJsonMap message;
  final _QueuedAcpPrompt queued;

  /// Completes with whether the bridge gave up the prompt, for a `take`.
  final Completer<bool>? taken;

  String get op => message['op']! as String;
}

/// The selection and any subsequent routing notices belong to the same
/// prompt. A refusal can arrive after the router has picked several models.
final class _TurnModelChange {
  _TurnModelChange({required this.activeModel, required this.previousModel});

  AcpActiveModel? activeModel;
  final AcpActiveModel? previousModel;
  final _markerOrders = Queue<int>();

  bool get hasMarkers => _markerOrders.isNotEmpty;

  void recordMarker(int order) {
    _markerOrders.addLast(order);
    // A long run can only roll back entries the timeline still retains.
    if (_markerOrders.length > const AcpTimelineLimits().maxEntries) {
      _markerOrders.removeFirst();
    }
  }

  void removeMarkers(AcpTimelineBuilder timeline) {
    for (final order in _markerOrders) {
      timeline.removeModelChange(order);
    }
  }
}

/// A prompt the bridge sent from its queue, until its turn is reported.
class _BridgeTurn {
  _BridgeTurn({
    required this.sharedId,
    required this.messageId,
    required this.outputAtDispatch,
    required this.turnToken,
    this.queued,
    this.modelChange,
  });

  final String sharedId;

  /// The prompt in the conversation, or `null` when it showed nothing.
  final String? messageId;
  final int outputAtDispatch;
  final int turnToken;

  /// The prompt as this chat had it queued, when it did.
  final _QueuedAcpPrompt? queued;

  /// Model transition recorded when this turn started, for refusal rollback.
  final _TurnModelChange? modelChange;
}

final class _ConcurrentV1Turn {
  _ConcurrentV1Turn({
    required this.attachment,
    required this.sessionId,
    this.detachedOrigin = false,
  }) : _remoteActive = detachedOrigin;

  final _BridgeAttachment attachment;
  final String sessionId;
  final bool detachedOrigin;
  final Set<int> activeSeqs = <int>{};
  final Completer<void> allSettled = Completer<void>();

  bool _remoteActive;
  int _nextSeq = 0;
  int _outcomeSeq = 0;
  AcpPromptResult? finalResult;
  AcpSessionError? lastError;
  bool hadError = false;
  bool finalized = false;

  bool get hasOutcome => _outcomeSeq > 0;

  int register() {
    final seq = ++_nextSeq;
    activeSeqs.add(seq);
    return seq;
  }

  bool hasOlderInFlight(int seq) => activeSeqs.any((active) => active < seq);

  void recordResult(int seq, AcpPromptResult result) {
    if (seq >= _outcomeSeq) {
      _outcomeSeq = seq;
      finalResult = result;
      lastError = null;
    }
  }

  void recordError(int seq, AcpSessionError error) {
    hadError = true;
    if (seq >= _outcomeSeq) {
      _outcomeSeq = seq;
      lastError = error;
      finalResult = null;
    }
  }

  void markRemoteIdle() {
    _remoteActive = false;
    _completeIfSettled();
  }

  bool finish(int seq) {
    activeSeqs.remove(seq);
    return _completeIfSettled();
  }

  bool _completeIfSettled() {
    if (_remoteActive || activeSeqs.isNotEmpty) {
      return false;
    }
    if (!allSettled.isCompleted) {
      allSettled.complete();
    }
    return true;
  }
}

final class _V2TurnOutcome {
  const _V2TurnOutcome.result(this.result) : error = null;

  const _V2TurnOutcome.error(this.error) : result = null;

  final AcpPromptResult? result;
  final Object? error;
}

/// A prompt from another device, or from the bridge without [peer], that came
/// while the conversation could not be shown. [messageId] names it there.
typedef _HeldRemotePrompt = ({
  List<AcpContentBlock> content,
  Object? requestId,
  AcpPeerPrompt? peer,
  String? messageId,
});

final class _V2SteerChunkEcho {
  _V2SteerChunkEcho(
    this.blocks, {
    this.localMessageId,
    int index = 0,
    int textOffset = 0,
    String? remoteId,
    bool remoteIdAuthoritative = false,
    this.fromAmbiguousOther = false,
  }) : _index = index,
       _textOffset = textOffset,
       _remoteId = _normalizeRemoteId(remoteId),
       _remoteIdAuthoritative =
           remoteIdAuthoritative && _normalizeRemoteId(remoteId) != null;

  final List<AcpContentBlock> blocks;
  final String? localMessageId;
  int _index;
  int _textOffset;
  String? _remoteId;
  bool _remoteIdAuthoritative;
  bool fromAmbiguousOther;

  static String? _normalizeRemoteId(String? remoteId) =>
      (remoteId == null || remoteId.isEmpty) ? null : remoteId;

  bool get complete => _index == blocks.length;
  bool get hasChunkProgress => _index > 0 || _textOffset > 0;
  int get index => _index;
  int get textOffset => _textOffset;
  String? get remoteId => _remoteId;
  bool get remoteIdAuthoritative => _remoteIdAuthoritative;

  bool isCompatibleRemoteId(String? remoteId) {
    final normalized = _normalizeRemoteId(remoteId);
    return _remoteId == null || normalized == null || _remoteId == normalized;
  }

  void bindAuthoritativeRemoteId(String? remoteId) {
    final normalized = _normalizeRemoteId(remoteId);
    if (normalized != null) {
      _remoteId = normalized;
      _remoteIdAuthoritative = true;
    }
  }

  void restoreProgress({
    required int index,
    required int textOffset,
    String? remoteId,
    bool remoteIdAuthoritative = false,
    bool fromAmbiguousOther = false,
  }) {
    final normalized = _normalizeRemoteId(remoteId);
    _index = index;
    _textOffset = textOffset;
    _remoteId = normalized;
    _remoteIdAuthoritative = remoteIdAuthoritative && normalized != null;
    this.fromAmbiguousOther = fromAmbiguousOther;
  }

  void reset() {
    _index = 0;
    _textOffset = 0;
    _remoteId = null;
    _remoteIdAuthoritative = false;
    fromAmbiguousOther = false;
  }

  void resetProgress() {
    _index = 0;
    _textOffset = 0;
    fromAmbiguousOther = false;
    if (!_remoteIdAuthoritative) {
      _remoteId = null;
    }
  }

  bool continueOnly(AcpContentBlock chunk, String? remoteId) {
    if (complete) return false;
    return _tryConsume(chunk, _normalizeRemoteId(remoteId));
  }

  bool advance(AcpContentBlock chunk, String? remoteId) {
    if (complete) return false;
    final normalized = _normalizeRemoteId(remoteId);
    if (_remoteIdAuthoritative &&
        normalized != null &&
        _remoteId != normalized) {
      return false;
    }
    if (_tryConsume(chunk, normalized)) {
      return complete;
    }
    if (_index == 0 &&
        _textOffset == 0 &&
        (_remoteId == null || _remoteIdAuthoritative)) {
      return false;
    }
    resetProgress();
    return _tryConsume(chunk, normalized) && complete;
  }

  bool _tryConsume(AcpContentBlock chunk, String? remoteId) {
    if (_remoteId != null && remoteId != null && _remoteId != remoteId) {
      return false;
    }
    final block = blocks[_index];
    if (block is AcpTextContent && chunk is AcpTextContent) {
      if ((chunk.text.isEmpty && block.text.isNotEmpty) ||
          !block.text.startsWith(chunk.text, _textOffset)) {
        return false;
      }
      _remoteId ??= remoteId;
      _textOffset += chunk.text.length;
      if (_textOffset < block.text.length) return true;
      _textOffset = 0;
      _index++;
      return true;
    }
    if (!const DeepCollectionEquality().equals(
      block.toJson(),
      chunk.toJson(),
    )) {
      return false;
    }
    _remoteId ??= remoteId;
    _textOffset = 0;
    _index++;
    return true;
  }
}

final class _SpeculativePriorEcho {
  _SpeculativePriorEcho({
    required this.localMessageId,
    required this.remoteId,
    required this.priorTurnActiveAtCompletion,
  });

  final String? localMessageId;
  final String remoteId;
  final bool priorTurnActiveAtCompletion;
}

final class _PendingV2Turn {
  _PendingV2Turn({
    required this.attachment,
    required this.wasForegroundActiveAtDispatch,
    this.priorV2Turn,
    this.priorLocalMessageId,
    this.steerLocalMessageId,
    this.steerContent,
    Iterable<_V2SteerChunkEcho> ignoredPriorEchoes = const [],
    Iterable<String> knownPriorRemoteMessageIds = const [],
  }) : _ignoredPriorEchoes = List<_V2SteerChunkEcho>.of(ignoredPriorEchoes),
       _authoritativePriorRemoteMessageIds = {
         for (final id in knownPriorRemoteMessageIds)
           if (id.isNotEmpty) id,
         for (final echo in ignoredPriorEchoes)
           if (echo.remoteIdAuthoritative && echo.remoteId != null)
             echo.remoteId!,
       };

  final _BridgeAttachment attachment;
  final bool wasForegroundActiveAtDispatch;
  final _PendingV2Turn? priorV2Turn;
  final String? priorLocalMessageId;
  final String? steerLocalMessageId;
  final List<AcpContentBlock>? steerContent;
  final Completer<_V2TurnOutcome> completer = Completer<_V2TurnOutcome>();
  Object? requestId;
  bool sent = false;
  bool inserted = false;
  bool sawPriorForegroundIdle = false;
  bool consumedByPriorTurn = false;
  bool sawSteerEcho = false;
  final List<_V2SteerChunkEcho> _ignoredPriorEchoes;
  final Set<String> _authoritativePriorRemoteMessageIds;
  final List<_SpeculativePriorEcho> _speculativeCompletedPriors =
      <_SpeculativePriorEcho>[];
  _V2SteerChunkEcho? _steerChunkEcho;
  String? _steerRemoteMessageId;
  String? _steerEchoRemoteId;
  bool _consumedBySteerEcho = false;
  bool _steerEchoPriorTurnActive = false;
  bool _consumedBySteerAck = false;
  _V2TurnOutcome? bufferedFastIdleOutcome;
  _V2TurnOutcome? _settledOutcome;

  _V2TurnOutcome? get settledOutcome => _settledOutcome;

  void markConsumedBySteerAck() {
    consumedByPriorTurn = true;
    _consumedBySteerAck = true;
  }

  void markConsumedBySteerEcho({required bool priorTurnActive}) {
    sent = true;
    _steerEchoPriorTurnActive = priorTurnActive;
    if (priorTurnActive) {
      consumedByPriorTurn = true;
      _consumedBySteerEcho = true;
    }
  }

  bool isKnownPriorRemoteMessageId(String? remoteId) {
    final normalized = _V2SteerChunkEcho._normalizeRemoteId(remoteId);
    if (normalized == null || normalized == _steerRemoteMessageId) {
      return false;
    }
    return _authoritativePriorRemoteMessageIds.contains(normalized) ||
        _speculativeCompletedPriors.any(
          (entry) => entry.remoteId == normalized,
        ) ||
        _ignoredPriorEchoes.any(
          (prior) => prior.remoteId == normalized && prior.hasChunkProgress,
        );
  }

  void bindPriorRemoteMessageId(String localMessageId, String remoteMessageId) {
    final normalized = _V2SteerChunkEcho._normalizeRemoteId(remoteMessageId);
    if (normalized == null) return;
    _authoritativePriorRemoteMessageIds.add(normalized);

    _V2SteerChunkEcho? stolenFromSteer;
    var steerEchoCompletedOnNormalized = false;
    if (_steerRemoteMessageId != normalized) {
      final activeSteer = _steerChunkEcho;
      if (activeSteer != null &&
          activeSteer.remoteId == normalized &&
          !activeSteer.remoteIdAuthoritative) {
        stolenFromSteer = activeSteer;
        _steerChunkEcho = null;
      }
      if (sawSteerEcho && _steerEchoRemoteId == normalized) {
        steerEchoCompletedOnNormalized = true;
        sawSteerEcho = false;
        _steerEchoRemoteId = null;
        if (_consumedBySteerEcho && !_consumedBySteerAck) {
          consumedByPriorTurn = false;
          _consumedBySteerEcho = false;
        }
      }
    }

    // Release any other unconfirmed prior echo that speculatively bound this
    // authoritative remote ID.
    _V2SteerChunkEcho? stolenFromOtherPrior;
    for (final prior in _ignoredPriorEchoes) {
      if (prior.localMessageId != localMessageId &&
          prior.remoteId == normalized &&
          !prior.remoteIdAuthoritative) {
        stolenFromOtherPrior ??= _V2SteerChunkEcho(
          prior.blocks,
          index: prior.index,
          textOffset: prior.textOffset,
          remoteId: normalized,
          fromAmbiguousOther: prior.fromAmbiguousOther,
        );
        prior.reset();
      }
    }
    final donated = stolenFromSteer ?? stolenFromOtherPrior;
    final donatedComplete =
        steerEchoCompletedOnNormalized || (donated?.complete ?? false);

    final priorIndex = _ignoredPriorEchoes.indexWhere(
      (prior) => prior.localMessageId == localMessageId,
    );
    if (priorIndex >= 0) {
      final prior = _ignoredPriorEchoes[priorIndex];
      final displacedRemoteId =
          prior.remoteId != null &&
              prior.remoteId != normalized &&
              !prior.remoteIdAuthoritative
          ? prior.remoteId!
          : null;
      final displacedIndex = prior.index;
      final displacedTextOffset = prior.textOffset;
      final displacedFromAmbiguousOther = prior.fromAmbiguousOther;

      if (donatedComplete) {
        _ignoredPriorEchoes.removeAt(priorIndex);
      } else if (displacedRemoteId != null) {
        if (donated != null && donated.hasChunkProgress) {
          prior.restoreProgress(
            index: donated.index,
            textOffset: donated.textOffset,
            remoteId: normalized,
            remoteIdAuthoritative: true,
          );
        } else {
          prior
            ..reset()
            ..bindAuthoritativeRemoteId(normalized);
        }
      } else {
        if (!prior.hasChunkProgress &&
            donated != null &&
            donated.hasChunkProgress) {
          prior.restoreProgress(
            index: donated.index,
            textOffset: donated.textOffset,
            remoteId: normalized,
            remoteIdAuthoritative: true,
          );
        } else {
          prior.bindAuthoritativeRemoteId(normalized);
        }
      }

      if (displacedRemoteId != null) {
        _reassignDisplacedPartialEcho(
          displacedRemoteId,
          index: displacedIndex,
          textOffset: displacedTextOffset,
          fromAmbiguousOther: displacedFromAmbiguousOther,
        );
      }
      return;
    }

    final completedIndex = _speculativeCompletedPriors.indexWhere(
      (entry) => entry.localMessageId == localMessageId,
    );
    if (completedIndex >= 0) {
      final entry = _speculativeCompletedPriors.removeAt(completedIndex);
      if (entry.remoteId != normalized) {
        if (!donatedComplete && steerContent != null) {
          _ignoredPriorEchoes.add(
            _V2SteerChunkEcho(
              steerContent!,
              localMessageId: localMessageId,
              index: donated?.index ?? 0,
              textOffset: donated?.textOffset ?? 0,
              remoteId: normalized,
              remoteIdAuthoritative: true,
            ),
          );
        }
        _reassignDisplacedCompletedEcho(
          entry.remoteId,
          priorTurnActiveAtCompletion: entry.priorTurnActiveAtCompletion,
        );
      }
    }
    _speculativeCompletedPriors.removeWhere(
      (entry) => entry.remoteId == normalized,
    );
  }

  void bindSteerRemoteMessageId(String remoteMessageId) {
    final normalized = _V2SteerChunkEcho._normalizeRemoteId(remoteMessageId);
    if (normalized == null) return;
    _steerRemoteMessageId = normalized;
    _authoritativePriorRemoteMessageIds.remove(normalized);

    _V2SteerChunkEcho? displacedFromSteer;
    var displacedSteerCompleted = false;
    final displacedSteerPriorTurnActive = _steerEchoPriorTurnActive;
    final activeSteer = _steerChunkEcho;
    if (activeSteer != null &&
        activeSteer.remoteId != null &&
        activeSteer.remoteId != normalized) {
      displacedFromSteer = activeSteer;
      _steerChunkEcho = null;
    }
    if (sawSteerEcho &&
        _steerEchoRemoteId != null &&
        _steerEchoRemoteId != normalized) {
      displacedSteerCompleted = true;
      sawSteerEcho = false;
      final oldEchoId = _steerEchoRemoteId!;
      displacedFromSteer ??= _V2SteerChunkEcho(
        steerContent ?? const [],
        index: steerContent?.length ?? 0,
        remoteId: oldEchoId,
      );
      _steerEchoRemoteId = null;
      if (_consumedBySteerEcho && !_consumedBySteerAck) {
        consumedByPriorTurn = false;
        _consumedBySteerEcho = false;
      }
    }

    var absorbedDisplacedSteer = false;
    for (var i = 0; i < _ignoredPriorEchoes.length; i++) {
      final prior = _ignoredPriorEchoes[i];
      if (prior.remoteId != normalized || prior.remoteIdAuthoritative) continue;
      final savedIndex = prior.index;
      final savedTextOffset = prior.textOffset;
      if (displacedSteerCompleted) {
        absorbedDisplacedSteer = true;
        final priorLocalId = prior.localMessageId;
        _ignoredPriorEchoes.removeAt(i);
        if (displacedFromSteer?.remoteId case final oldRemoteId?) {
          _recordSpeculativeCompletedPrior(
            localMessageId: priorLocalId,
            remoteId: oldRemoteId,
            priorTurnActive: displacedSteerPriorTurnActive,
          );
        }
      } else if (displacedFromSteer != null &&
          displacedFromSteer.hasChunkProgress) {
        absorbedDisplacedSteer = true;
        prior.restoreProgress(
          index: displacedFromSteer.index,
          textOffset: displacedFromSteer.textOffset,
          remoteId: displacedFromSteer.remoteId,
        );
      } else {
        prior.reset();
      }
      if (!sawSteerEcho &&
          steerContent != null &&
          steerContent!.isNotEmpty &&
          (savedIndex > 0 || savedTextOffset > 0)) {
        _steerChunkEcho = _V2SteerChunkEcho(
          steerContent!,
          index: savedIndex,
          textOffset: savedTextOffset,
          remoteId: normalized,
          remoteIdAuthoritative: true,
        );
      }
      break;
    }

    final completedIndex = _speculativeCompletedPriors.indexWhere(
      (entry) => entry.remoteId == normalized,
    );
    if (completedIndex >= 0) {
      final entry = _speculativeCompletedPriors.removeAt(completedIndex);
      if (displacedSteerCompleted && !absorbedDisplacedSteer) {
        absorbedDisplacedSteer = true;
        if (displacedFromSteer?.remoteId case final oldRemoteId?) {
          _recordSpeculativeCompletedPrior(
            localMessageId: entry.localMessageId,
            remoteId: oldRemoteId,
            priorTurnActive: displacedSteerPriorTurnActive,
          );
        }
      } else if (steerContent != null) {
        final handoff = !absorbedDisplacedSteer ? displacedFromSteer : null;
        if (handoff != null) {
          absorbedDisplacedSteer = true;
        }
        _ignoredPriorEchoes.add(
          _V2SteerChunkEcho(
            steerContent!,
            localMessageId: entry.localMessageId,
            index: handoff?.index ?? 0,
            textOffset: handoff?.textOffset ?? 0,
            remoteId: handoff?.remoteId,
          ),
        );
      }
      if (!sawSteerEcho) {
        sawSteerEcho = true;
        _steerEchoRemoteId = normalized;
        markConsumedBySteerEcho(
          priorTurnActive: entry.priorTurnActiveAtCompletion,
        );
      }
    }

    if (!absorbedDisplacedSteer && displacedFromSteer != null) {
      if (displacedSteerCompleted) {
        if (displacedFromSteer.remoteId case final oldRemoteId?) {
          for (var i = 0; i < _ignoredPriorEchoes.length; i++) {
            final other = _ignoredPriorEchoes[i];
            if (!other.hasChunkProgress &&
                other.isCompatibleRemoteId(oldRemoteId)) {
              _ignoredPriorEchoes.removeAt(i);
              _recordSpeculativeCompletedPrior(
                localMessageId: other.localMessageId,
                remoteId: oldRemoteId,
                priorTurnActive: displacedSteerPriorTurnActive,
              );
              break;
            }
          }
        }
      } else if (displacedFromSteer.hasChunkProgress) {
        for (final other in _ignoredPriorEchoes) {
          if (!other.hasChunkProgress &&
              other.isCompatibleRemoteId(displacedFromSteer.remoteId)) {
            other.restoreProgress(
              index: displacedFromSteer.index,
              textOffset: displacedFromSteer.textOffset,
              remoteId: displacedFromSteer.remoteId,
            );
            break;
          }
        }
      }
    }

    final currentSteer = _steerChunkEcho;
    if (currentSteer != null &&
        (currentSteer.remoteId == null ||
            currentSteer.remoteId == normalized)) {
      currentSteer.bindAuthoritativeRemoteId(normalized);
    }
  }

  void _recordSpeculativeCompletedPrior({
    required String? localMessageId,
    required String remoteId,
    required bool priorTurnActive,
  }) {
    if (_authoritativePriorRemoteMessageIds.contains(remoteId) ||
        remoteId == _steerRemoteMessageId) {
      return;
    }
    if (_speculativeCompletedPriors.any((e) => e.remoteId == remoteId)) {
      return;
    }
    _speculativeCompletedPriors.add(
      _SpeculativePriorEcho(
        localMessageId: localMessageId,
        remoteId: remoteId,
        priorTurnActiveAtCompletion: priorTurnActive,
      ),
    );
  }

  void _reassignDisplacedPartialEcho(
    String remoteId, {
    required int index,
    required int textOffset,
    required bool fromAmbiguousOther,
  }) {
    if (index == 0 && textOffset == 0) return;
    if (_authoritativePriorRemoteMessageIds.contains(remoteId)) {
      for (final other in _ignoredPriorEchoes) {
        if (!other.hasChunkProgress && other.isCompatibleRemoteId(remoteId)) {
          other.restoreProgress(
            index: index,
            textOffset: textOffset,
            remoteId: remoteId,
            remoteIdAuthoritative: true,
            fromAmbiguousOther: fromAmbiguousOther,
          );
          return;
        }
      }
      return;
    }
    if (remoteId != _steerRemoteMessageId) {
      for (final other in _ignoredPriorEchoes) {
        if (!other.hasChunkProgress && other.isCompatibleRemoteId(remoteId)) {
          other.restoreProgress(
            index: index,
            textOffset: textOffset,
            remoteId: remoteId,
            fromAmbiguousOther: fromAmbiguousOther,
          );
          return;
        }
      }
    }
    final expected = steerContent;
    if (!sawSteerEcho &&
        expected != null &&
        expected.isNotEmpty &&
        (_steerChunkEcho == null || !_steerChunkEcho!.hasChunkProgress)) {
      _steerChunkEcho = _V2SteerChunkEcho(
        expected,
        index: index,
        textOffset: textOffset,
        remoteId: remoteId,
        remoteIdAuthoritative: remoteId == _steerRemoteMessageId,
      );
    }
  }

  void _reassignDisplacedCompletedEcho(
    String remoteId, {
    required bool priorTurnActiveAtCompletion,
  }) {
    if (_authoritativePriorRemoteMessageIds.contains(remoteId)) return;
    if (remoteId != _steerRemoteMessageId) {
      for (var i = 0; i < _ignoredPriorEchoes.length; i++) {
        final other = _ignoredPriorEchoes[i];
        if (!other.hasChunkProgress && other.isCompatibleRemoteId(remoteId)) {
          _ignoredPriorEchoes.removeAt(i);
          _recordSpeculativeCompletedPrior(
            localMessageId: other.localMessageId,
            remoteId: remoteId,
            priorTurnActive: priorTurnActiveAtCompletion,
          );
          return;
        }
      }
    }
    if (!sawSteerEcho) {
      sawSteerEcho = true;
      _steerEchoRemoteId = remoteId;
      markConsumedBySteerEcho(priorTurnActive: priorTurnActiveAtCompletion);
    }
  }

  bool _matchesSteerContent(List<AcpContentBlock> incoming) {
    final expected = steerContent;
    if (expected == null ||
        expected.isEmpty ||
        expected.length != incoming.length) {
      return false;
    }
    const equality = DeepCollectionEquality();
    for (var i = 0; i < incoming.length; i++) {
      if (!equality.equals(expected[i].toJson(), incoming[i].toJson())) {
        return false;
      }
    }
    return true;
  }

  void observeKnownPriorUserMessage(
    List<AcpContentBlock> incoming, {
    required bool authoritative,
    required bool priorTurnActive,
    String? localMessageId,
    String? remoteId,
  }) {
    final normalized = _V2SteerChunkEcho._normalizeRemoteId(remoteId);
    if (authoritative && normalized != null) {
      _authoritativePriorRemoteMessageIds.add(normalized);
    }
    final matchesSteer = _matchesSteerContent(incoming);
    for (var i = _ignoredPriorEchoes.length - 1; i >= 0; i--) {
      final prior = _ignoredPriorEchoes[i];
      final matches =
          (localMessageId != null && prior.localMessageId == localMessageId) ||
          (normalized != null && prior.remoteId == normalized);
      if (!matches) continue;
      _ignoredPriorEchoes.removeAt(i);
      if (normalized != null) {
        if (authoritative || prior.remoteIdAuthoritative) {
          _authoritativePriorRemoteMessageIds.add(normalized);
        } else if (matchesSteer) {
          _recordSpeculativeCompletedPrior(
            localMessageId: prior.localMessageId ?? localMessageId,
            remoteId: normalized,
            priorTurnActive: priorTurnActive,
          );
        }
      }
    }
  }

  void observeKnownPriorChunkEcho(
    AcpContentBlock chunk, {
    required bool authoritative,
    required bool priorTurnActive,
    String? localMessageId,
    String? remoteId,
  }) {
    final normalized = _V2SteerChunkEcho._normalizeRemoteId(remoteId);
    if (authoritative && normalized != null) {
      _authoritativePriorRemoteMessageIds.add(normalized);
    }
    for (var i = 0; i < _ignoredPriorEchoes.length; i++) {
      final prior = _ignoredPriorEchoes[i];
      final matchesByLocal =
          localMessageId != null && prior.localMessageId == localMessageId;
      final matchesByRemote =
          normalized != null && prior.remoteId == normalized;
      if (!matchesByLocal && !matchesByRemote) continue;
      if (prior.continueOnly(chunk, normalized)) {
        if (prior.complete) {
          _ignoredPriorEchoes.removeAt(i);
          final effectiveRemoteId = prior.remoteId ?? normalized;
          if (effectiveRemoteId != null) {
            if (authoritative || prior.remoteIdAuthoritative) {
              _authoritativePriorRemoteMessageIds.add(effectiveRemoteId);
            } else {
              _recordSpeculativeCompletedPrior(
                localMessageId: prior.localMessageId ?? localMessageId,
                remoteId: effectiveRemoteId,
                priorTurnActive: priorTurnActive,
              );
            }
          }
        }
        return;
      }
      if (prior.fromAmbiguousOther && matchesByRemote) {
        prior.reset();
        return;
      }
      _ignoredPriorEchoes.removeAt(i);
      return;
    }
  }

  bool observeUserMessageEcho(
    List<AcpContentBlock> incoming, {
    required bool priorTurnActive,
    String? remoteId,
  }) {
    final expected = steerContent;
    if (sawSteerEcho ||
        expected == null ||
        expected.isEmpty ||
        expected.length != incoming.length) {
      return false;
    }
    const equality = DeepCollectionEquality();
    for (var i = 0; i < incoming.length; i++) {
      if (!equality.equals(expected[i].toJson(), incoming[i].toJson())) {
        return false;
      }
    }
    final normalized = _V2SteerChunkEcho._normalizeRemoteId(remoteId);
    if (normalized == null || normalized != _steerRemoteMessageId) {
      for (var i = 0; i < _ignoredPriorEchoes.length; i++) {
        final prior = _ignoredPriorEchoes[i];
        if (!prior.isCompatibleRemoteId(normalized)) continue;
        _ignoredPriorEchoes.removeAt(i);
        if (normalized != null) {
          if (prior.remoteIdAuthoritative) {
            _authoritativePriorRemoteMessageIds.add(normalized);
          } else {
            _recordSpeculativeCompletedPrior(
              localMessageId: prior.localMessageId,
              remoteId: normalized,
              priorTurnActive: priorTurnActive,
            );
          }
        }
        return false;
      }
    }
    if (_steerRemoteMessageId != null &&
        normalized != null &&
        normalized != _steerRemoteMessageId) {
      return false;
    }
    sawSteerEcho = true;
    _steerEchoRemoteId = normalized;
    return true;
  }

  bool observeUserMessageChunkEcho(
    AcpContentBlock chunk,
    String? remoteId, {
    required bool priorTurnActive,
  }) {
    final expected = steerContent;
    if (sawSteerEcho || expected == null || expected.isEmpty) return false;
    final normalized = _V2SteerChunkEcho._normalizeRemoteId(remoteId);

    final activeSteer = _steerChunkEcho;
    if (activeSteer != null &&
        activeSteer.hasChunkProgress &&
        activeSteer.isCompatibleRemoteId(normalized) &&
        activeSteer.continueOnly(chunk, normalized)) {
      if (activeSteer.complete) {
        sawSteerEcho = true;
        _steerEchoRemoteId = activeSteer.remoteId ?? normalized;
        return true;
      }
      return false;
    }

    if (normalized == null || normalized != _steerRemoteMessageId) {
      var matchedPriorIndex = -1;
      for (var i = 0; i < _ignoredPriorEchoes.length; i++) {
        final prior = _ignoredPriorEchoes[i];
        if (prior.hasChunkProgress && prior.continueOnly(chunk, normalized)) {
          matchedPriorIndex = i;
          break;
        }
      }
      if (matchedPriorIndex < 0) {
        if (normalized == null) {
          for (var i = _ignoredPriorEchoes.length - 1; i >= 0; i--) {
            final prior = _ignoredPriorEchoes[i];
            if (!prior.hasChunkProgress || prior.remoteId != null) continue;
            if (prior.fromAmbiguousOther) {
              prior.reset();
            } else {
              _ignoredPriorEchoes.removeAt(i);
            }
          }
        }
        for (var i = 0; i < _ignoredPriorEchoes.length; i++) {
          final prior = _ignoredPriorEchoes[i];
          if (!prior.hasChunkProgress &&
              prior.continueOnly(chunk, normalized)) {
            matchedPriorIndex = i;
            break;
          }
        }
      }
      if (matchedPriorIndex >= 0) {
        final prior = _ignoredPriorEchoes[matchedPriorIndex];
        if (prior.complete) {
          _ignoredPriorEchoes.removeAt(matchedPriorIndex);
          final effectiveRemoteId = prior.remoteId ?? normalized;
          if (effectiveRemoteId != null) {
            if (prior.remoteIdAuthoritative) {
              _authoritativePriorRemoteMessageIds.add(effectiveRemoteId);
            } else {
              _recordSpeculativeCompletedPrior(
                localMessageId: prior.localMessageId,
                remoteId: effectiveRemoteId,
                priorTurnActive: priorTurnActive,
              );
            }
          }
        }
        return false;
      }
    }

    final matcher = _steerChunkEcho ??= _V2SteerChunkEcho(
      expected,
      remoteId: _steerRemoteMessageId,
      remoteIdAuthoritative: _steerRemoteMessageId != null,
    );
    if (matcher.advance(chunk, normalized)) {
      sawSteerEcho = true;
      _steerEchoRemoteId = matcher.remoteId ?? normalized;
      return true;
    }
    return false;
  }

  void clearPriorTurnPendingEcho() {
    final priorId = priorLocalMessageId;
    if (priorId == null) return;
    _ignoredPriorEchoes.removeWhere(
      (prior) => prior.localMessageId == priorId && !prior.hasChunkProgress,
    );
  }

  void settle(_V2TurnOutcome outcome) {
    if (!completer.isCompleted) {
      _settledOutcome = outcome;
      completer.complete(outcome);
    }
  }
}

/// Maximum retained entries for session-scoped lists (plan steps, available
/// commands, config options) that a misbehaving agent could otherwise grow
/// without bound. Oldest entries are dropped, keeping the most recent state.
const _maxSessionListEntries = 200;
const _sessionUpdateTurnMaxCount = 16;
const _sessionUpdateTurnTimeBudget = Duration(milliseconds: 4);

/// Work per turn while a background attach applies its history.
const _backgroundSessionUpdateTurnTimeBudget = Duration(milliseconds: 2);

/// Pause after each background turn, leaving most of each frame to the UI.
const _backgroundSessionUpdatePause = Duration(milliseconds: 8);

/// Owns the normalized state and streaming lifecycle for one ACP session.
class _SessionController {
  _SessionController({
    required AcpSessionManager manager,
    required this.attachment,
    required String providerLabel,
    required List<String> launchArgv,
    required String cwd,
    required _ResolvedWorkspace workspace,
    required DateTime Function() clock,
    required DiagnosticsLogger diagnostics,
    required AcpPermissionPolicy permissionPolicy,
    required bool freshBridge,
    required Duration detachedTurnPollInterval,
    AcpWindowOrigin? origin,
    bool preserveHostYoloPermissions = false,
    bool inheritPermissionPolicy = false,
    bool unarchiveBeforeEstablish = false,
    bool fallbackToFreshSessionOnMissing = false,
    bool hadConfirmedHistory = false,
    this.openedByUser = true,
    AcpPendingHandoffContext? initialPendingHandoffContext,
  }) : _manager = manager,
       _origin = origin,
       _providerLabel = providerLabel,
       _launchArgv = List<String>.unmodifiable(launchArgv),
       _cwd = cwd,
       _workspace = workspace,
       _clock = clock,
       _diagnostics = diagnostics,
       _permissionPolicy = permissionPolicy,
       _preserveHostYoloPermissions = preserveHostYoloPermissions,
       _applyInheritedPermissions =
           inheritPermissionPolicy ||
           permissionPolicy == AcpPermissionPolicy.readOnly,
       _freshBridge = freshBridge,
       _unarchiveBeforeEstablish = unarchiveBeforeEstablish,
       _fallbackToFreshSessionOnMissing = fallbackToFreshSessionOnMissing,
       _hadConfirmedHistory = hadConfirmedHistory,
       _detachedTurnPollInterval = detachedTurnPollInterval,
       _initialPendingHandoffContext = initialPendingHandoffContext,
       _lastViewedAt = clock();

  /// A chat as [reopened] has it, detached as if its connection had just been
  /// lost.
  factory _SessionController.fromSavedChat(
    AcpReopenedChat reopened, {
    required AcpSessionManager manager,
    required DateTime Function() clock,
    required DiagnosticsLogger diagnostics,
    required Duration detachedTurnPollInterval,
  }) {
    final AcpReopenedChat(:chat, :timeline) = reopened;
    final controller = _SessionController(
      manager: manager,
      attachment: _BridgeAttachment.closed(chat.key),
      providerLabel: chat.state.providerLabel,
      launchArgv: const <String>[],
      cwd: chat.state.cwd,
      workspace: const _ResolvedWorkspace(),
      clock: clock,
      diagnostics: diagnostics,
      permissionPolicy: chat.state.permissionPolicy,
      freshBridge: false,
      detachedTurnPollInterval: detachedTurnPollInterval,
      hadConfirmedHistory: true,
      openedByUser: false,
    );
    return controller
      .._savedChat = chat
      .._key = chat.key
      .._openSessionId = chat.key.acpSessionId
      .._timelineBuilder = (timeline..rebindClock(clock))
      .._lastAcknowledgedBridgeSequence = chat.sequence
      .._savedThrough = (chat.key.bridge, chat.sequence)
      .._childParents.addAll(chat.childParents)
      .._childCwds.addAll(chat.childCwds)
      .._childDirectories.addAll(chat.childDirectories)
      .._childPermissionOverrides.addAll({
        for (final child in chat.askingChildren) child: AcpPermissionPolicy.ask,
        for (final MapEntry(:key, :value)
            in chat.childPermissionPolicies.entries)
          key:
              chat.askingChildren.contains(key) &&
                  AcpPermissionPolicy.ask.index < value.index
              ? AcpPermissionPolicy.ask
              : value,
      })
      .._rewoundChildren.addAll(chat.rewoundChildren)
      .._childLabels.addAll(timeline.childLabels)
      .._remoteToLocalUserMessageIds.addAll(chat.localUserMessageIds)
      .._state = chat.state.copyWith(timeline: timeline.snapshot());
  }

  final AcpSessionManager _manager;

  /// The copy this chat was shown from after the app restarted, until it has
  /// reattached.
  AcpSavedChat? _savedChat;

  /// Whether a reattach found that the bridge no longer had all that came
  /// after [_savedChat].
  var _copyOutdated = false;

  /// Whether what the bridge sends does not go on from [_savedChat]: some of
  /// it is missing, or the bridge has started anew since it was looked up. The
  /// copy then stays as it is until the chat is opened afresh.
  bool _leavesSavedChat() {
    final saved = _savedChat;
    if (saved == null) return false;
    final startedAt = attachment.handshakeMetadata?.startedAt;
    if (startedAt != null &&
        !startedAt.isAtSameMomentAs(saved.bridgeStartedAt)) {
      _copyOutdated = true;
    }
    return _copyOutdated;
  }

  /// Listens to what the bridge sends this chat, none of which may reach a
  /// saved copy that it does not go on from.
  StreamSubscription<T> _listenToBridge<T>(
    Stream<T> stream,
    void Function(T event) onEvent,
  ) => stream.listen((event) {
    if (!_leavesSavedChat()) onEvent(event);
  });

  /// Whether the reattach in progress joins a turn that already ran when the
  /// bridge was looked up.
  var _joiningTurn = false;

  /// Whether a turn ran when the bridge took this device in.
  bool get _turnRanAtAttach =>
      attachment.handshakeMetadata?.hasTurnInFlightFor(_key.acpSessionId) ??
      false;

  /// Whether this chat is a saved copy that [bridge] cannot bring up to date.
  bool isOutdatedCopyFor(MonkeyMuxAcpBridgeMetadata bridge) {
    final saved = _savedChat;
    return saved != null && (_copyOutdated || !saved.continuesOn(bridge));
  }

  /// Takes what a chat opened now would be given, before the reattach that
  /// opens this one from its saved copy.
  void _openFromCopyAs(
    _ResolvedLaunch launch, {
    required AcpPermissionPolicy permissionPolicy,
    required bool preserveHostYoloPermissions,
    required _ResolvedWorkspace workspace,
    required bool workspaceChosen,
  }) {
    _launchArgv = List<String>.unmodifiable(launch.argv);
    _permissionPolicy = permissionPolicy;
    _preserveHostYoloPermissions = preserveHostYoloPermissions;
    _workspace = workspace;
    if (workspaceChosen) _workspaceUnsent = true;
    _update((s) => s.copyWith(permissionPolicy: permissionPolicy));
  }

  Timer? _saveTimer;
  DateTime? _savedAt;
  // The bridge output the last saved copy includes.
  (AcpBridgeKey, int)? _savedThrough;

  /// Cleared once this chat was stopped or deleted, and its copy with it.
  var _savesCopies = true;

  static const _saveInterval = Duration(minutes: 1);

  /// Saves this chat on the device soon, if it is idle and has new output,
  /// but not more than once in [_saveInterval].
  void _scheduleSave() {
    if (_saveTimer != null || !_canSave) return;
    final delay = _manager._savedChatDelay;
    final next = _savedAt?.add(_saveInterval).difference(_clock());
    _saveTimer = Timer(next == null || next < delay ? delay : next, _save);
  }

  /// Whether a copy made now would be complete: every output up to
  /// [_BridgeAttachment.lastDeliveredSequence] is in the conversation, and
  /// nothing waits here that a restart would lose.
  bool get _canSave {
    if (_manager._savedChats == null ||
        !_savesCopies ||
        _disposed ||
        !_holdsAttachment ||
        !_state.attached ||
        _state.status != AcpConnectionStatus.ready ||
        _isAgentWorking ||
        _promptQueue.isNotEmpty ||
        _historyReplayPublicationHeld ||
        _sessionUpdatesApplied != _sessionUpdatesEnqueued ||
        !attachment.sharesAttach) {
      return false;
    }
    final registry = attachment.capabilityService?.registry;
    final warning = _state.warning?.kind;
    return attachment.lastDeliveredSequence > 0 &&
        _savedThrough !=
            (attachment.bridgeKey, attachment.lastDeliveredSequence) &&
        attachment.handshakeMetadata != null &&
        _key.acpSessionId.isNotEmpty &&
        !_timelineBuilder.isEmpty &&
        // Requests are not saved, and an attach with this mark would not
        // bring back one that came before it. Another chat's count too.
        (registry == null ||
            (registry.requests.isEmpty &&
                registry.awaitingElicitations.isEmpty)) &&
        _state.pendingHandoffContext == null &&
        _pendingV2Turn == null &&
        _pendingV2SteerTurn == null &&
        _concurrentV1Turn == null &&
        _bridgeTurns.isEmpty &&
        _heldRemotePrompts.isEmpty &&
        _pendingBridgeSessionSetups.isEmpty &&
        _setupStatus == null &&
        _historyLoadDone == null &&
        _rewoundRest == null &&
        _replacementSessionId == null &&
        !_needsInitialHistory &&
        !_historyGap &&
        !_repeatsHistory &&
        !_historyRestoreUnavailable &&
        warning != AcpSessionErrorKind.historyUnavailable &&
        warning != AcpSessionErrorKind.replayOverflow;
  }

  void _save() {
    _saveTimer?.cancel();
    _saveTimer = null;
    if (!_canSave) return;
    final store = _manager._savedChats!;
    _savedAt = _clock();
    _savedThrough = (attachment.bridgeKey, attachment.lastDeliveredSequence);
    final timeline = estimatedTimelineBytes > store.maxChatBytes
        ? null
        : _timelineBuilder.record();
    if (timeline == null) {
      // An earlier copy would only fall further behind.
      unawaited(store.forget(_key));
      return;
    }
    unawaited(
      store.save(
        AcpSavedChat(
          state: _state.copyWith(timeline: const AcpTimeline.empty()),
          sequence: attachment.lastDeliveredSequence,
          bridgeStartedAt: attachment.handshakeMetadata!.startedAt,
          childParents: Map.of(_childParents),
          childCwds: Map.of(_childCwds),
          childDirectories: Map.of(_childDirectories),
          askingChildren: [
            for (final MapEntry(:key, :value)
                in _childPermissionOverrides.entries)
              if (value == AcpPermissionPolicy.ask) key,
          ],
          childPermissionPolicies: Map.of(_childPermissionOverrides),
          rewoundChildren: _rewoundChildren.toList(growable: false),
          localUserMessageIds: Map.of(_remoteToLocalUserMessageIds),
        ),
        timeline,
      ),
    );
  }

  DateTime _lastViewedAt;

  /// Most recent timestamp when the user viewed or activated this session.
  DateTime get lastViewedAt => _lastViewedAt;

  /// Records that this session was viewed or activated now.
  void markViewed() {
    _lastViewedAt = _clock();
  }

  /// Approximate in-memory size of this controller's retained timeline.
  int get estimatedTimelineBytes => approximateTimelineBytes(_state.timeline);

  bool _isDetachedForMemoryBudget({
    required String? selectedKeyValue,
    String? exemptKeyValue,
  }) {
    if (_disposed || _state.attached || _holdsAttachment) return false;
    if (_state.status != AcpConnectionStatus.detached || isHeldElsewhere) {
      return false;
    }
    if (_loadingTimelineBuilder != null ||
        _isActivelyLoadingSession ||
        _historyLoadDone != null) {
      return false;
    }
    // Never evict sessions with an active/in-flight turn or pending approval
    // tool context.
    if (_isPromptOpen ||
        _pendingV2Turn != null ||
        _pendingV2SteerTurn != null ||
        _pendingPermissionRequests.isNotEmpty) {
      return false;
    }
    // Only evict sessions whose conversation history can be cleanly reloaded
    // via `session/load` when reopened.
    if (_key.acpSessionId.isEmpty ||
        _historyRestoreUnavailable ||
        !(_knownInitialization?.agentCapabilities.loadSession ?? false) ||
        canFallbackToFreshSessionOnMissing) {
      return false;
    }
    // Exclude sessions sharing an active bridge attachment with another live
    // attached controller.
    if (_manager._liveAttachment(_key.bridge) != null) {
      return false;
    }
    final keyValue = _state.key.value;
    if (keyValue == selectedKeyValue || keyValue == exemptKeyValue) {
      return false;
    }
    return true;
  }

  bool _trimDetachedTimelineForMemoryBudget() {
    if (_disposed ||
        _state.attached ||
        _holdsAttachment ||
        _state.timeline.entries.isEmpty) {
      return false;
    }
    final pendingMessageIds = <String>{
      for (final prompt in _promptQueue) prompt.localMessageId,
      for (final queued in _state.timeline.queuedPrompts) ?queued.messageId,
    };
    // Preserve overflow state directly inside the replacement builder before
    // publishing its snapshot, while keeping normal limits for future appends.
    final overflowMarker =
        AcpTimelineBuilder(
          limits: const AcpTimelineLimits(maxEntryBytes: 0),
          clock: _clock,
        )..appendQuestionResponse(const [
          (question: 'x', answer: null, note: null),
        ]);
    _timelineBuilder = AcpTimelineBuilder(clock: _clock)
      ..retainConversationIfEmpty(overflowMarker)
      ..retainPendingPromptsFrom(
        _timelineBuilder,
        pendingMessageIds: pendingMessageIds,
      );
    // Reset replay cursor and require full history recovery on reopen (even if
    // the provider also supports `session/resume`, if a turn is active on
    // reopen, or if a sibling opens a shared attachment in the meantime). A
    // long conversation opens from its end again.
    final long = _isLongConversation;
    _lastAcknowledgedBridgeSequence = 0;
    _needsInitialHistory = true;
    _historyGap = true;
    _historyGapTried = false;
    _historyLoadedOn = null;
    _loadedHistoryCleanly = false;
    _startedEmptyWithoutHistory = false;
    _remoteToLocalUserMessageIds.clear();
    _mergedPermissionToolCalls.clear();
    _state = _state.copyWith(
      timeline: _timelineBuilder.snapshot(),
      earlierMessages: long && _agentLoadsHistory
          ? AcpEarlierMessages.onHost
          : null,
      clearHandoffContextResetAfterOrder: true,
    );
    _commitPublishedState();
    return true;
  }

  /// Shared bridge attachment backing this session.
  _BridgeAttachment attachment;

  final String _providerLabel;

  // Only meaningful in this process. Never persist a connection ID with a chat.
  AcpWindowOrigin? _origin;

  /// Exact provider argv this session's agent was launched with. Reused, with
  /// a method's arguments appended, to rerun the agent for terminal sign-in.
  List<String> _launchArgv;

  _ResolvedLaunch get _currentLaunch => _ResolvedLaunch(
    origin: _origin,
    providerId: _key.providerId,
    label: _providerLabel,
    argv: _launchArgv,
  );

  String _cwd;
  _ResolvedWorkspace _workspace;
  // A child is registered synchronously on receipt, ahead of any capability
  // requests that follow it in the same read from the shared bridge.
  final _childParents = <String, String>{};
  final _childPermissionOverrides = <String, AcpPermissionPolicy>{};

  AcpPermissionPolicy _effectiveChildPermissionPolicy(String child) {
    var effective = _permissionPolicy;
    final seen = <String>{};
    String? current = child;
    while (current != null && seen.add(current)) {
      if (_childPermissionOverrides[current] case final override?
          when override.index < effective.index) {
        effective = override;
      }
      current = _childParents[current];
    }
    return effective;
  }

  static AcpPermissionPolicy? _subagentPermissionOverride(AcpJsonMap fields) =>
      switch (AcpJson.object(
        AcpJson.object(fields['_meta'])?['monkeyssh'],
      )?['permissionPolicy']) {
        'readOnly' => AcpPermissionPolicy.readOnly,
        'ask' => AcpPermissionPolicy.ask,
        _ => null,
      };

  /// Subagents launched by history that a rewind removed. One can still be
  /// running. Its requests are shown, since it waits for the answer, but
  /// nothing else brings it back unless a load does.
  final _rewoundChildren = <String>{};

  /// Those of [_rewoundChildren] that the history load under way lists. They
  /// are back once its history is adopted, and stay removed if it is not.
  Set<String>? _childrenBackInLoad;
  final _childLabels = <String, AcpChildLabel>{};
  Map<String, AcpChildLabel>? _loadingChildLabels;
  Map<String, ({bool needsTitle, bool needsDescription})>?
  _deferredLoadLabelFields;
  final _childCwds = <String, String>{};
  final _childDirectories = <String, List<String>>{};
  bool _ownsSession(String? id) =>
      id != null && (id == _key.acpSessionId || _childParents.containsKey(id));
  String? _childScope(String id) => id == _key.acpSessionId ? null : id;
  String? _workspaceNotice;
  final DateTime Function() _clock;
  final DiagnosticsLogger _diagnostics;
  AcpPermissionPolicy _permissionPolicy;
  bool _preserveHostYoloPermissions;
  bool _applyInheritedPermissions;
  bool _enforcingReadOnlyControls = false;
  bool get _skipSavedPermissionOptions =>
      _preserveHostYoloPermissions || _applyInheritedPermissions;
  AcpPermissionPolicy get _effectivePermissionPolicy =>
      effectiveAcpPermissionPolicy(
        providerId: _key.providerId,
        localPolicy: _permissionPolicy,
        configOptions: _state.configOptions,
        modeState: _state.modeState,
      );
  bool _freshBridge;
  bool _unarchiveBeforeEstablish;
  bool _fallbackToFreshSessionOnMissing;
  final bool _hadConfirmedHistory;
  final AcpPendingHandoffContext? _initialPendingHandoffContext;
  var _startedEmptyWithoutHistory = false;
  var _loadedHistoryCleanly = false;
  var _hadPromptSubmission = false;
  var _hadCompletedTurn = false;
  var _fellBackToFreshSession = false;
  AcpAgentConfigPreferences? _savedConfigForNewSession;

  /// Whether this controller still needs `session/unarchive` before
  /// establishing its stored session.
  bool get needsUnarchiveBeforeEstablish => _unarchiveBeforeEstablish;

  /// Whether this session is confirmed to have had no messages or conversation
  /// activity, so restarting its agent process should start a fresh session
  /// directly instead of trying to resume an unpersisted session ID.
  bool get isConfirmedEmptyForRestart =>
      _startedEmptyWithoutHistory &&
      !_hadConfirmedHistory &&
      !_hadPromptSubmission &&
      !_hadCompletedTurn &&
      !_historyRestoreUnavailable &&
      _state.timeline.isEmpty &&
      !_state.timeline.overflowed &&
      _state.lastStopReason == null &&
      _state.lastTurnUsage == null &&
      _state.activeTurnToken == 0 &&
      _state.plan.isEmpty &&
      _state.childStates.isEmpty &&
      _state.liveTools.isEmpty &&
      _state.v2BackgroundWork.isEmpty &&
      _state.pendingPermissions.isEmpty &&
      _state.pendingWrites.isEmpty &&
      _state.pendingElicitations.isEmpty &&
      _state.awaitingElicitations.isEmpty &&
      _state.warning?.kind != AcpSessionErrorKind.historyUnavailable &&
      _state.warning?.kind != AcpSessionErrorKind.replayOverflow;

  /// Whether this session has no confirmed conversation turns locally, so a
  /// restart whose `session/load` or `session/resume` reports a missing
  /// session may safely fall back to a fresh `session/new` session.
  bool get canFallbackToFreshSessionOnMissing =>
      !_hadConfirmedHistory &&
      !_hadCompletedTurn &&
      !_state.timeline.overflowed &&
      _state.lastStopReason == null &&
      _state.lastTurnUsage == null &&
      _state.plan.isEmpty &&
      _state.childStates.isEmpty &&
      _state.liveTools.isEmpty &&
      _state.v2BackgroundWork.isEmpty &&
      !_state.timeline.entries.any(
        (entry) =>
            entry is! AcpMessageEntry ||
            entry.role != AcpMessageRole.user ||
            !entry.isLocalPrompt,
      );
  // A new controller has no local prompts, even after a complete bridge replay:
  // providers can omit prompt echoes and return only setup from session/resume.
  bool _needsInitialHistory = false;

  /// Whether output is missing from this copy of the conversation that the
  /// bridge will not send again: it no longer had it, or a history load that
  /// took it in ended early. Loading the conversation brings it back.
  bool _historyGap = false;

  /// Whether a load to fill [_historyGap] already ran on this attachment. One
  /// that failed runs again only after a reattach or for a newly found gap.
  bool _historyGapTried = false;

  /// How many history loads in a row lost part of their own replay, on this
  /// attachment.
  ///
  /// The replay of a long conversation can be more than the bridge keeps, and
  /// then a load that loses its connection finds a new gap every time. Loading
  /// again without end kept such a chat flickering between reconnecting and
  /// ready. Reopening the chat or restarting the agent tries afresh.
  int _lossyHistoryLoads = 0;

  /// One repeat covers a connection that dropped by chance.
  static const _maxLossyHistoryLoads = 2;

  /// Whether this copy lacks something that a load should bring now.
  bool get _historyGapFillable =>
      (_wantsEarlierMessages ||
          _repeatsHistory ||
          (_historyGap && !_isLongConversation)) &&
      _lossyHistoryLoads < _maxLossyHistoryLoads;

  /// Whether the user asked for the messages left on the host.
  bool _wantsEarlierMessages = false;

  /// Whether this copy may have parts of the conversation twice: the replay of
  /// a load it does not listen for came as new output, or still can.
  bool _repeatsHistory = false;

  /// Whether what ran as this chat attached can be such a load. The bridge
  /// says only that a request runs.
  bool _watchesForReplay = false;

  /// How large a conversation is that does not load unless the user asks.
  ///
  /// The agent sends all of it, during which the chat cannot be used. Over a
  /// phone's connection that has taken minutes, and a connection that dropped
  /// meanwhile began it again. Such a chat opens with the end that the bridge
  /// sends by itself, and offers the rest.
  static const _longConversationBytes = 2 * 1024 * 1024;

  bool get _isLongConversation =>
      _state.earlierMessages != AcpEarlierMessages.none ||
      estimatedTimelineBytes >= _longConversationBytes;

  /// Marks output as missing from this copy, and offers to load it where that
  /// does not happen by itself.
  void _noteHistoryGap() {
    _historyGap = true;
    if (_state.earlierMessages == AcpEarlierMessages.none &&
        _isLongConversation) {
      _offerEarlierMessages();
    }
  }

  bool get _agentLoadsHistory =>
      _knownInitialization?.agentCapabilities.loadSession ?? false;

  void _offerEarlierMessages() {
    if (!_agentLoadsHistory &&
        !attachment.leftEarlierMessages(_key.acpSessionId)) {
      return;
    }
    _update((s) => s.copyWith(earlierMessages: AcpEarlierMessages.onHost));
  }

  /// Takes the end of the conversation, which came with the attach, as the
  /// history of this chat if it is long. Returns whether it did.
  bool _takeLongTail() {
    if (!_needsInitialHistory ||
        _freshBridge ||
        !_openedBlank ||
        !identical(_openedAttachment, attachment) ||
        (attachment.replayedBytes(_key.acpSessionId) < _longConversationBytes &&
            // The bridge has the rest, and sends it as the user goes there.
            !attachment.leftEarlierMessages(_key.acpSessionId)) ||
        // All of it can belong to another chat on this bridge.
        _timelineBuilder.isEmpty) {
      return false;
    }
    _needsInitialHistory = false;
    _historyLoadedOn = attachment;
    if (attachment.deliveredWholeConversation(_key.acpSessionId)) {
      _update((s) => s.copyWith(earlierMessages: AcpEarlierMessages.none));
    } else {
      _offerEarlierMessages();
    }
    _diagnostics.info(
      'acp.session',
      'opened_from_tail',
      fields: {'replayedBytes': attachment.replayedBytes(_key.acpSessionId)},
    );
    return true;
  }

  /// Waits for what the bridge sends with the attach to be in the timeline.
  Future<void> _takeInReplay(bool Function()? cancelled) async {
    final epoch = _listeningEpoch;
    await attachment.waitForReplay();
    await _drainHistoryReplayNotifications();
    _checkSetupAuthorization(cancelled);
    if (epoch != _listeningEpoch) throw const AcpConnectionClosedException();
  }

  /// Opens a chat whose agent works already. The agent can be asked for its
  /// history only once it is done, but the end of a long one is enough.
  Future<void> _joinRunningTurn(bool Function()? cancelled) async {
    if (!_needsInitialHistory) return;
    _watchesForReplay = true;
    try {
      await _takeInReplay(cancelled);
    } on TimeoutException {
      // A chat that shows nothing yet can fill while it is open.
      if (_beforeReopen != null) rethrow;
      return;
    }
    if (!_takeLongTail()) _keepCopyOverShortTail();
  }

  /// Goes back to the copy that this chat was to be opened anew in place of,
  /// when the bridge has only a short part of the conversation. Showing that
  /// would take messages away, and the rest is long to load.
  void _keepCopyOverShortTail() {
    if (_beforeReopen?.needsInitialHistory ?? true) return;
    _tailFallsShort = true;
    throw const _OutdatedCopyException();
  }

  /// Set until the reattach that goes on from the old copy has ended.
  bool _tailFallsShort = false;

  /// What this chat held when a reattach began to open it anew. It shows this
  /// until the new copy is ready, and keeps it if the connection drops first.
  ({
    AcpTimelineBuilder timeline,
    int acknowledged,
    bool needsInitialHistory,
    bool repeatsHistory,
    Map<String, String> messageIds,
  })?
  _beforeReopen;

  /// Whether a reattach should open this chat anew, from the end of the
  /// conversation that the bridge sends, instead of going on after a gap.
  bool get _reopensFromTail =>
      (_historyGap || _repeatsHistory) &&
      _isLongConversation &&
      _savedChat == null &&
      _beforeReopen == null &&
      !_tailFallsShort &&
      _promptQueue.isEmpty &&
      !_promptActive;

  void _beginReopen() {
    _holdHistoryReplayPublication();
    _beforeReopen = (
      timeline: _timelineBuilder,
      acknowledged: _lastAcknowledgedBridgeSequence,
      needsInitialHistory: _needsInitialHistory,
      repeatsHistory: _repeatsHistory,
      messageIds: Map.of(_remoteToLocalUserMessageIds),
    );
    _latePictures.keepPicturesOf(_timelineBuilder.snapshot());
    // Reserve the local message IDs, which the agent may still name.
    _timelineBuilder = AcpTimelineBuilder(clock: _clock)
      ..retainPendingPromptsFrom(_timelineBuilder, pendingMessageIds: const {});
    _lastAcknowledgedBridgeSequence = 0;
    _needsInitialHistory = true;
    _historyGap = false;
    _repeatsHistory = false;
    _historyLoadedOn = null;
    _remoteToLocalUserMessageIds.clear();
    _mergedPermissionToolCalls.clear();
    _offerEarlierMessages();
  }

  void _finishReopen() {
    if (_beforeReopen == null) return;
    _beforeReopen = null;
    // Its place was in the copy this one replaces.
    _state = _state.copyWith(clearHandoffContextResetAfterOrder: true);
    _finishHistoryReplayPublication();
    if (!_historyGap) _clearReplayOverflowWarning();
    _diagnostics.info('acp.session', 'reopened_from_tail');
  }

  void _undoReopen() {
    final before = _beforeReopen;
    if (before == null) return;
    _beforeReopen = null;
    _timelineBuilder = before.timeline;
    _lastAcknowledgedBridgeSequence = before.acknowledged;
    _needsInitialHistory = before.needsInitialHistory;
    _historyGap = true;
    _repeatsHistory = before.repeatsHistory;
    _remoteToLocalUserMessageIds
      ..clear()
      ..addAll(before.messageIds);
    _finishHistoryReplayPublication();
    _state = _state.copyWith(timeline: _timelineBuilder.snapshot());
    _managerNotificationPending = true;
  }

  /// The attachment this chat already loaded its history on.
  _BridgeAttachment? _historyLoadedOn;

  /// The attachment this chat opened to reattach, and so has listened to from
  /// its first output. Another chat's had delivered output before.
  _BridgeAttachment? _openedAttachment;

  /// Whether this chat showed nothing when it opened [_openedAttachment], so
  /// that a conversation replayed from its start is not there twice.
  bool _openedBlank = true;

  /// Whether the agent has yet to be given [_workspace].
  bool _workspaceUnsent = false;

  /// Whether the last session setup had nothing to ask the agent for.
  bool _setupSkipped = false;
  bool _awaitingRecoveryMode = false;
  String? _loadRecoveryMode;

  AcpJsonMap get _recoveryMeta => {
    if (_loadRecoveryMode != null)
      'monkeyssh': {'restoreMode': _loadRecoveryMode},
  };

  void _useWorkspace(_ResolvedWorkspace workspace) {
    if (!workspace.setsUpLike(_workspace)) _workspaceUnsent = true;
    _workspace = workspace;
  }

  /// Counts the times this chat stopped listening to its attachment. A
  /// history load begun before the last one has missed part of its replay.
  int _listeningEpoch = 0;

  /// Completes when the running history load is over, or `null` without one.
  Future<void>? _historyLoadDone;

  /// Whether the transport lost its connection during the running load.
  bool _loadLostConnection = false;

  /// Whether the bridge no longer had all the output from that time, which
  /// may have been part of the replay.
  bool _loadMissedOutput = false;

  /// The transcript tail a running history load holds back from the timeline.
  final _loadReplayedTail = <AcpSessionNotification>[];

  /// Set while a check for a running turn, or the load that follows it, must
  /// not be overtaken by a prompt handed to the bridge.
  Object? _sharingHold;
  final Duration _detachedTurnPollInterval;
  AcpCopilotEventBridge? _copilotBridge;
  _TurnModelChange? _currentModelChange;
  var _sessionSetupChangeCount = 0;
  var _configOptionUpdateCount = 0;
  var _currentModeUpdateCount = 0;
  void Function(AcpSessionNotification notification)? _onLoadReplayActivity;
  _PendingV2Turn? _pendingV2Turn;
  _PendingV2Turn? _pendingV2SteerTurn;
  AcpSessionExecutionState? _liveRootExecutionState;
  AcpSessionExecutionState? _appliedRootExecutionState;
  AcpNoticeUpdate? _activeRetryNotice;
  var _unpromptedTurnGeneration = 0;
  final LinkedHashMap<String, String> _remoteToLocalUserMessageIds =
      LinkedHashMap<String, String>();
  static const _maxCorrelatedUserMessageIds = 512;

  bool get _isPromptOpen =>
      _promptActive ||
      _detachedTurnInFlight ||
      _state.promptStatus != AcpPromptStatus.idle;

  /// Whether the agent or a subagent works, on a prompt or by itself. What
  /// comes next can refer to what only this run of the app knows.
  bool get _isAgentWorking =>
      _isPromptOpen ||
      _backgroundWork.state.agentTurn ||
      _liveRootExecutionState == AcpSessionExecutionState.running ||
      _liveRootExecutionState == AcpSessionExecutionState.requiresAction ||
      _state.v2BackgroundWork.isNotEmpty ||
      _state.childStates.values.any((child) => _isChildWorking(child.status)) ||
      (_copilotBridge?.hasActiveTasks ?? false);

  /// Whether this attachment has heard from the agent whether it works, or
  /// waits to hear so. What is replayed after that is not history, but what
  /// came during a break in the connection.
  bool get _followsRootState =>
      _liveRootExecutionState != null ||
      identical(_pendingV2Turn?.attachment, attachment) ||
      identical(_pendingV2SteerTurn?.attachment, attachment);

  bool get _isActivelyLoadingSession =>
      attachment.client.connection.isLoadingSession(_key.acpSessionId);

  AcpCopilotEventBridge? _ensureCopilotBridge() {
    if (_copilotBridge != null) return _copilotBridge;
    if (isAcpCopilotProvider(
      providerId: _key.providerId,
      agentInfo: _knownInitialization?.agentInfo,
    )) {
      _copilotBridge = AcpCopilotEventBridge(
        clock: _clock,
        knownCompactions: _timelineBuilder
            .snapshot()
            .entries
            .whereType<AcpActivityRecord>()
            .map((entry) => entry.id),
      );
    }
    return _copilotBridge;
  }

  late AcpTimelineBuilder _timelineBuilder = AcpTimelineBuilder(clock: _clock);
  late final AcpBackgroundWorkTracker _backgroundWork =
      AcpBackgroundWorkTracker(
        clock: _clock,
        onExpired: () {
          if (!_disposed) _syncBackgroundWork();
        },
      );
  AcpTimelineBuilder? _loadingTimelineBuilder;
  // What this isolate wrote to its own loading timeline while a worker
  // isolate was building the real one, or `null` when none is. The worker
  // stops before anything that writes there, so these are stragglers from
  // before it started; they are written again to the worker's timeline when
  // it arrives.
  List<_TimelineWrite>? _historyLoadLateWrites;
  // The attachment whose notifications currently confirm live activity.
  _BridgeAttachment? _liveActivityAttachment;
  final Queue<AcpSessionNotification> _pendingSessionUpdates =
      Queue<AcpSessionNotification>();
  final Queue<({int afterEnqueued, AcpSessionSetupResult setup, bool live})>
  _pendingBridgeSessionSetups =
      Queue<({int afterEnqueued, AcpSessionSetupResult setup, bool live})>();
  // Notifications that were history when they arrived: bridge replay or a
  // session/load in flight. They get no live time.
  final _historicalNotifications = Expando<bool>('historical ACP update');
  // Those of them that arrived during a session/load. What a bridge replays
  // otherwise did happen in this conversation, while the app was not there.
  final _loadNotifications = Expando<bool>('ACP update during a load');
  Future<void>? _sessionUpdatePumpFuture;
  Timer? _sessionUpdateCoalesceTimer;
  final _streamCoalesceWatch = Stopwatch();
  Duration? _lastStreamPumpElapsed;
  var _streamCoalesceResetEpoch = 0;
  var _sessionUpdatesEnqueued = 0;
  var _sessionUpdatesApplied = 0;
  var _rootOutputRevision = 0;
  var _coalescingSessionUpdateNotifications = false;
  var _historyReplayPublicationHeld = false;
  var _historyRestoreUnavailable = false;
  AcpConnectionStatus? _setupStatus;
  var _managerNotificationPending = false;
  final Queue<_QueuedAcpPrompt> _promptQueue = Queue<_QueuedAcpPrompt>();

  /// Select options the user changed while a turn ran, by option ID, with
  /// the value chosen: the agent accepted it and has not reported it yet.
  final Map<String, ({String value, String replaces})> _deferredConfigValues =
      <String, ({String value, String replaces})>{};
  var _queuedPromptBytes = 0;
  var _promptActive = false;
  Completer<void>? _promptDrainDone;
  _QueuedAcpPrompt? _activePrompt;
  _ConcurrentV1Turn? _concurrentV1Turn;
  var _activeTurnToken = 0;
  var _detachedTurnInFlight = false;
  var _detachedTurnObservedIdle = false;
  var _detachedTurnRefreshesSetup = true;
  Completer<void>? _detachedTurnIdleCompleter;
  EngagementTimer? _detachedTurnStatusTimer;
  // Something said that a turn may have ended, and the bridge has not been
  // asked since: see [_onTurnEndHint].
  var _turnEndHinted = false;
  // Checks made for a hint since the monitor's timer last ran out, or the chat
  // last became busy.
  var _hintedTurnChecks = 0;
  static const _maxHintedTurnChecks = 3;
  // The requests that carried the prompts of the turn the monitor waits for,
  // or null when it joined the turn and cannot know.
  Set<Object>? _detachedTurnRequests;
  static const _maxDetachedTurnRequests = 32;
  // Requests answered that no monitor waited for. A setup shows the prompts it
  // held back only afterwards, and one of these may have carried the last.
  final _answeredRequests = <Object>{};
  Timer? _recentPersistTimer;
  var _detachedTurnMonitorGeneration = 0;
  var _lastAcknowledgedBridgeSequence = 0;
  // Permission requests whose tool call was already merged into the timeline.
  final _mergedPermissionToolCalls = <String>{};

  StreamSubscription<AcpSessionNotification>? _updatesSub;
  StreamSubscription<AcpExtensionNotification>? _extensionNotificationsSub;
  StreamSubscription<McpUiToolEvent>? _mcpUiToolEventsSub;
  StreamSubscription<AcpHostPrompt>? _hostPromptsSub;
  StreamSubscription<AcpPeerPrompt>? _peerPromptsSub;
  StreamSubscription<AcpPeerPromptWithdrawn>? _peerPromptWithdrawalsSub;
  StreamSubscription<AcpSharedQueue>? _sharedQueuesSub;
  StreamSubscription<AcpQueueReply>? _queueRepliesSub;
  StreamSubscription<AcpQueueDone>? _queueDoneSub;
  StreamSubscription<AcpJsonMap>? _unclaimedResponsesSub;
  // The changes to the bridge's queue it has yet to answer, by reference.
  final _queueOps = <String, _PendingQueueOp>{};
  var _nextQueueOpRef = 0;
  // Prompts cancelled here that the bridge may still list.
  final _sharedRemoved = <String>{};
  // The bridge whose queue this chat's queued prompts wait in.
  String? _sharedQueueBridge;
  // Prompts the bridge sent from its queue whose turn is yet to be
  // reported, by the request that carried each.
  final _bridgeTurns = <Object, _BridgeTurn>{};
  static const _maxBridgeTurns = 32;
  // Set while the bridge is asked for a prompt to steer with.
  var _takingForSteer = false;

  /// Whether a prompt this device sends itself has yet to be written. The
  /// bridge is told of the prompts behind it only after, or it could send
  /// one of them first.
  var _writingOwnPrompt = false;
  // Whether the transport was connected when its state was last reported.
  var _queueTransportConnected = false;
  // Whether this attachment has already completed at least one connected
  // handshake, so subsequent connected transitions trigger handoff refresh.
  var _hadTransportConnect = false;
  // A prompt from outside this client arrived while its own turn ran. Queued
  // prompts wait until its turn is known to have ended.
  var _remotePromptCrossedOwnTurn = false;
  // Message ID of the crossed remote prompt so a confirmed model transition
  // can be inserted immediately before it.
  String? _crossedRemotePromptMessageId;
  // Re-establish the in-use model baseline from the next remote history or
  // setup restore after a detach, reconnect, or history reload.
  var _reseedActiveModelFromRemote = false;
  // Questions to the bridge, still unanswered, about whether such a turn runs.
  var _crossedRemotePromptChecks = 0;
  // Prompts from elsewhere that arrived while this device was loading the
  // conversation.
  final _heldRemotePrompts = <_HeldRemotePrompt>[];
  // How many of them came before a load was answered. The conversation the
  // load brought may include those, and cannot include the later ones.
  var _heldRemotePromptsBeforeLoad = 0;
  static const _maxHeldRemotePrompts = 16;
  // The latest prompts shown for other devices, by the ID of the request
  // that carried each, for a steer the agent then declines.
  final _peerPromptMessageIds = <Object, String>{};
  // Model transitions recorded for peer/bridge prompts, keyed by request ID,
  // so a withdrawn or pre-admission refused prompt rolls back cleanly.
  final _peerPromptModelChanges = <Object, _TurnModelChange>{};
  static const _maxPeerPromptMessageIds = 32;
  StreamSubscription<void>? _backgroundWorkChangesSub;
  StreamSubscription<AcpSessionSetupResult>? _sessionSetupsSub;
  var _handoffConfigGeneration = 0;
  var _handoffConfigDeferredUntilConnect = false;
  var _handoffConfiguredWithAgents = false;
  var _sentDiscoveryFailureOnAttachment = false;
  AcpPermissionPolicy? _lastConfiguredHandoffPolicy;
  var _handoffDeliveryInFlight = false;
  Future<void>? _handoffConfigFuture;
  Timer? _handoffRetryTimer;
  var _handoffRetryAttempts = 0;
  static const _maxHandoffRetryAttempts = 5;
  StreamSubscription<List<cap.AcpPendingClientRequest>>? _capabilityRequestsSub;
  StreamSubscription<MonkeyMuxAcpTransportState>? _transportSub;
  StreamSubscription<MonkeyMuxAcpBridgeException>? _transportErrorSub;
  StreamSubscription<AcpAuthStatus>? _authStatusSub;
  StreamSubscription<AcpQuotaSnapshot?>? _quotaSub;
  int? _authRequiredQuerySequence;
  int? _authRequiredUpdateCount;
  final LinkedHashMap<String, McpUiModelContext> _mcpUiModelContexts =
      LinkedHashMap<String, McpUiModelContext>();

  late AcpSessionState _state;
  AcpSessionState? _publishedState;
  late AcpSessionKey _key;
  Object? _attachmentLease;
  bool get _holdsAttachment => _attachmentLease != null;

  /// Whether the user opened this session here. Only those are recorded as
  /// recent; a background attach is not, until the user opens it.
  bool openedByUser = true;

  var _backgroundIngest = false;

  /// Takes in and applies this session's output as background work while a
  /// background attach loads it, or at full speed. See
  /// [AcpBridgeSession.setBackgroundIngest].
  void setBackgroundIngest({required bool background}) {
    _backgroundIngest = background;
    attachment.setBackgroundIngest(background: background);
  }

  var _disposed = false;

  /// Current immutable working state.
  AcpSessionState get state => _state;

  /// Last state atomically committed to aggregate manager listeners.
  AcpSessionState get publishedState => _publishedState ?? _state;

  // The transport can reconnect several times during one session setup.
  // Publish that setup phase alongside the real status so a retry remains
  // actionable without interrupting the conversation's loading view.
  bool get _restoringSession =>
      _setupStatus != null &&
      _state.key.acpSessionId.isNotEmpty &&
      switch (_state.status) {
        AcpConnectionStatus.connecting ||
        AcpConnectionStatus.initializing ||
        AcpConnectionStatus.reconnecting => true,
        _ => false,
      };

  void _commitPublishedState() {
    var next = _restoringSession
        ? _state.copyWith(restoringSession: true)
        : _state;
    if (_catchUp case final catchUp?) {
      final left = _manager._catchUpStep - catchUp.elapsed;
      if (left <= Duration.zero) {
        _catchUpTimer?.cancel();
        _catchUpTimer = null;
        catchUp.reset();
      } else if (!identical(next.timeline, publishedState.timeline)) {
        next = next.copyWith(timeline: publishedState.timeline);
        // Nothing else may come to show them.
        _catchUpTimer ??= Timer(left, () {
          _catchUpTimer = null;
          if (_catchUp != null && !_disposed) {
            _manager._onControllerChanged(this);
          }
        });
      }
    }
    _publishedState = next;
  }

  /// Runs while the bridge sends what this chat missed, from when messages
  /// were last shown.
  Stopwatch? _catchUp;

  /// Shows the messages held back once they have waited long enough.
  Timer? _catchUpTimer;

  bool get _holdsMissed => switch (_catchUp) {
    final catchUp? => catchUp.elapsed < _manager._catchUpStep,
    null => false,
  };

  void _endCatchUp() {
    _catchUp = null;
    _catchUpTimer?.cancel();
    _catchUpTimer = null;
  }

  /// Completes once what the chat missed is shown.
  Future<void>? _caughtUp;

  /// Shows what the bridge sends on a new connection in one step.
  ///
  /// It sends every update the chat missed. Shown as they come, minutes of
  /// messages run past the reader in a second.
  Future<void> _showMissedAtOnce() async {
    if (_historyReplayPublicationHeld || _timelineBuilder.isEmpty) return;
    _endCatchUp();
    final catchUp = _catchUp = Stopwatch()..start();
    try {
      await attachment.waitForReplay();
      await _drainHistoryReplayNotifications();
    } on Object {
      // What has come is shown. The next connection brings the rest.
    }
    if (!identical(_catchUp, catchUp)) return;
    _endCatchUp();
    if (!_disposed && !_historyReplayPublicationHeld) {
      _manager._onControllerChanged(this);
    }
  }

  /// Bridge key of the attachment currently backing this session.
  AcpBridgeKey get bridgeKey => _key.bridge;

  /// Whether another device holds this session's input, leaving it read-only.
  bool get isHeldElsewhere => _state.remoteWriter != null;

  /// Whether prompts are waiting behind the active turn.
  bool get hasQueuedPrompts => _promptQueue.isNotEmpty;

  /// The stored session being loaded to replace this one in place, if any.
  ///
  /// While it is set this session takes no new prompt, since a turn started
  /// now would be cut off when the replacement takes over. It also shows the
  /// requests the loading session raises: the load cannot finish until the
  /// user answers them, and this is the chat on screen.
  String? _replacementSessionId;

  /// Stops and detaches asked for and not done yet. Queued prompts wait
  /// while there are any.
  int _dispatchHolds = 0;
  bool _queueResendDeferred = false;

  void _endReplacement() {
    if (_replacementSessionId == null) return;
    _replacementSessionId = null;
    if (_disposed) return;
    // Drop the requests borrowed from the session that did not take over.
    _onCapabilityRequestsChanged(
      attachment.capabilityService?.registry.requests ??
          const <cap.AcpPendingClientRequest>[],
    );
  }

  bool _showsRequestsFor(String? sessionId) =>
      _ownsSession(sessionId) ||
      (sessionId != null && sessionId == _replacementSessionId);

  /// Updates who holds this read-only session's input, keeping whether this
  /// device lost it.
  void refreshRemoteWriter(MonkeyMuxAcpLeaseHolder holder) {
    final transportState = _state.transportState;
    final current = _state.remoteWriter;
    if (transportState == null || current == null) return;
    _update(
      (s) => s.copyWith(
        transportState: MonkeyMuxAcpTransportState(
          status: transportState.status,
          bridgeId: transportState.bridgeId,
          lastDeliveredSequence: transportState.lastDeliveredSequence,
          writer: MonkeyMuxAcpRemoteWriter(
            label: holder.label,
            lastActiveAt: holder.lastActiveAt,
            leaseLost: current.leaseLost,
          ),
        ),
      ),
    );
  }

  void updateWorkingDirectory(String cwd) {
    if (_cwd == cwd) {
      return;
    }
    _cwd = cwd;
    // The agent runs in the old one until it sets the session up again.
    _workspaceUnsent = true;
    _update((state) => state.copyWith(cwd: cwd));
  }

  void _syncPermissionPolicies([AcpClientCapabilityService? targetService]) {
    final service = targetService ?? attachment.capabilityService;
    if (service == null) return;
    if (_key.acpSessionId.isNotEmpty) {
      service.setSessionPermissionPolicy(_key.acpSessionId, _permissionPolicy);
    }
    for (final child in _childParents.keys) {
      service.setSessionPermissionPolicy(
        child,
        _effectiveChildPermissionPolicy(child),
      );
    }
    if (_replacementSessionId case final replacement?) {
      service.setSessionPermissionPolicy(replacement, _permissionPolicy);
    }
  }

  /// Gives this session's fs/terminal requests its own root set on the
  /// shared capability service: the working directory, plus the additional
  /// directories only when the agent advertises them and so was sent them.
  /// A new session's id is known only once session/new returns; until then
  /// only the bridge's working directory is allowed.
  void _syncAllowedRoots([AcpClientCapabilityService? targetService]) {
    final shared =
        (attachment.initialization ?? _state.initialization)
            ?.agentCapabilities
            .session
            .additionalDirectories ??
        false;
    final root = _key.acpSessionId;
    if (root.isEmpty) return;
    final service = targetService ?? attachment.capabilityService;
    if (service == null) return;
    final rootDirectories = shared
        ? _workspace.additionalDirectories
        : const <String>[];
    service.setSessionAllowedRoots(root, [_cwd, ...rootDirectories]);
    final workingDirectories = {root: _cwd};
    final additionalDirectories = {root: rootDirectories};
    // An announcement always follows its parent's. Explicit null restores
    // inheritance, including subsequent changes to any ancestor's workspace.
    for (final entry in _childParents.entries) {
      final child = entry.key;
      final cwd = _childCwds[child] ?? workingDirectories[entry.value]!;
      final dirs =
          _childDirectories[child] ?? additionalDirectories[entry.value]!;
      workingDirectories[child] = cwd;
      additionalDirectories[child] = dirs;
      service.setSessionAllowedRoots(child, [
        cwd,
        ...dirs,
      ], rootSessionId: root);
    }
  }

  static bool _supportsAntigravitySystemPromptAppend(
    AcpAgentCapabilities caps,
  ) {
    final agy =
        AcpJson.objectField(caps.meta, 'antigravity') ??
        AcpJson.objectField(
          AcpJson.objectField(caps.extensions, '_meta') ??
              const <String, Object?>{},
          'antigravity',
        );
    final systemPrompt = agy == null
        ? null
        : AcpJson.objectField(agy, 'systemPrompt');
    return systemPrompt?['append'] == true;
  }

  /// Filters this session's workspace by the agent's advertised capabilities
  /// and surfaces a non-blocking notice for anything that could not be sent.
  Future<AcpSessionWorkspaceSetup> _workspaceSetup(
    AcpInitializeResult? init,
  ) async {
    final resolvedInit =
        init ?? attachment.initialization ?? _state.initialization;
    final capabilities =
        resolvedInit?.agentCapabilities ?? const AcpAgentCapabilities();
    final useAntigravitySystemPrompt =
        !capabilities.session.systemPrompt &&
        _supportsAntigravitySystemPromptAppend(capabilities);
    final setup = planAcpSessionWorkspaceSetup(
      instructions: useAntigravitySystemPrompt ? null : _workspace.instructions,
      systemPromptMode: _workspace.systemPromptMode,
      mcpServers: _workspace.mcpServers,
      additionalDirectories: _workspace.additionalDirectories,
      capabilities: capabilities,
      isV2: resolvedInit?.isV2 ?? false,
    );
    if (_workspace.mcpServers.isNotEmpty ||
        _workspace.additionalDirectories.isNotEmpty) {
      _diagnostics.info(
        'acp.session',
        'workspace_setup',
        fields: {
          'mcpServerCount': setup.mcpServers.length,
          'mcpUnsupportedCount': setup.unsupportedMcpServerCount,
          'mcpUnreadableCount': setup.unreadableMcpServerCount,
          'additionalDirectoryCount': setup.additionalDirectories.length,
          'additionalDirectoriesUnsupported':
              setup.additionalDirectoriesUnsupported,
        },
      );
    }
    _applyWorkspaceNotice(setup.notice);
    return await _offersHandoff()
        ? setup.withMcpServer(acpHandoffMcpServerEntry(_handoffScope))
        : setup;
  }

  /// Names this session to the bridge's handoff server, so the bridge can
  /// tell which session's agent made a call.
  late final String _handoffScope = _newHandoffScope();
  static final _handoffScopeRandom = Random.secure();

  static String _newHandoffScope() => [
    for (var index = 0; index < 16; index++)
      _handoffScopeRandom.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ].join();

  /// Whether this session's agent is given the handoff tools at setup. The
  /// bridge of a chat that was itself handed a task does not offer them.
  Future<bool> _offersHandoff() async {
    if (!attachment.supportsAgentHandoff) return false;
    final host = _manager.handoffHost;
    if (host == null) return false;
    return await host.offersHandoffForHost(_key.hostId);
  }

  void _resetHandoffAttachmentState() {
    _handoffConfigGeneration++;
    _handoffConfigFuture = null;
    _handoffRetryTimer?.cancel();
    _handoffRetryTimer = null;
    _handoffRetryAttempts = 0;
    _handoffConfigDeferredUntilConnect = false;
    _handoffConfiguredWithAgents = false;
    _sentDiscoveryFailureOnAttachment = false;
    _lastConfiguredHandoffPolicy = null;
    _handoffDeliveryInFlight = false;
    _hadTransportConnect = false;
    _queueTransportConnected = false;
  }

  void _scheduleHandoffRetry() {
    if (_disposed ||
        !_holdsAttachment ||
        _handoffRetryAttempts >= _maxHandoffRetryAttempts) {
      return;
    }
    final delay =
        _manager._handoffRetryBaseDelay * (1 << _handoffRetryAttempts);
    _handoffRetryAttempts++;
    _handoffRetryTimer?.cancel();
    _handoffRetryTimer = Timer(delay, () {
      _handoffRetryTimer = null;
      if (_disposed || !_holdsAttachment) return;
      unawaited(_configureHandoff(isRetry: true));
    });
  }

  Future<void> _awaitLatestHandoffConfig() async {
    while (!_disposed && _holdsAttachment) {
      final pending = _handoffConfigFuture;
      if (pending == null) break;
      await pending;
    }
  }

  /// Tells the bridge how to start other agents, so it can carry out this
  /// session's handoffs while the app is away. Working that out asks the host
  /// what is installed, so it runs beside session setup, never ahead of it.
  Future<void> _configureHandoff({
    bool isRetry = false,
    AcpPermissionPolicy? policyOverride,
  }) {
    final future = _runConfigureHandoff(
      isRetry: isRetry,
      policyOverride: policyOverride,
    );
    _handoffConfigFuture = future;
    unawaited(
      future.whenComplete(() {
        if (identical(_handoffConfigFuture, future)) {
          _handoffConfigFuture = null;
        }
      }),
    );
    return future;
  }

  Future<void> _runConfigureHandoff({
    bool isRetry = false,
    AcpPermissionPolicy? policyOverride,
  }) async {
    final host = _manager.handoffHost;
    if (host == null ||
        _disposed ||
        !_holdsAttachment ||
        _awaitingRecoveryMode) {
      return;
    }
    if (!attachment.supportsAgentHandoff) {
      // On reconnect with retained initialization, ensureInitialized() returns
      // before the new transport receives the bridge hello that advertises
      // agent_handoff. Defer until the transport connects.
      _handoffConfigDeferredUntilConnect = true;
      return;
    }
    _handoffConfigDeferredUntilConnect = false;
    _handoffRetryTimer?.cancel();
    _handoffRetryTimer = null;
    if (!isRetry) _handoffRetryAttempts = 0;
    final generation = ++_handoffConfigGeneration;
    final policy = policyOverride ?? _effectivePermissionPolicy;
    final autoApprove = policy == AcpPermissionPolicy.yolo;
    final enabled = await host.offersHandoffForHost(_key.hostId);
    final config = enabled
        ? await host.configFor(
            _key.hostId,
            autoApprove: autoApprove,
            permissionPolicy: policy,
          )
        : AcpHandoffConfig(
            enabled: false,
            autoApprove: autoApprove,
            permissionPolicy: policy,
          );
    if (_disposed ||
        generation != _handoffConfigGeneration ||
        !_holdsAttachment) {
      return;
    }
    final downgradingPolicy =
        _lastConfiguredHandoffPolicy != null &&
        policy.index < _lastConfiguredHandoffPolicy!.index;
    if (config.enabled && config.discoveryFailed) {
      _scheduleHandoffRetry();
      if ((_handoffConfiguredWithAgents ||
              (isRetry && _sentDiscoveryFailureOnAttachment)) &&
          !downgradingPolicy) {
        _diagnostics.warning(
          'acp.handoff',
          'configure_deferred',
          fields: {'hostId': _key.hostId, 'attempt': _handoffRetryAttempts},
        );
        return;
      }
    }
    try {
      await attachment.client.configureHandoff(
        config.toJson(
          sessionId: _key.acpSessionId.isEmpty ? null : _key.acpSessionId,
          initialize: AcpClient.initializeParams(
            capabilities:
                attachment.capabilityService?.unattendedCapabilities ??
                AcpClient.defaultCapabilities,
          ),
        ),
      );
      _lastConfiguredHandoffPolicy = config.permissionPolicy;
      if (!config.enabled) {
        _handoffConfiguredWithAgents = false;
        _sentDiscoveryFailureOnAttachment = false;
      } else if (!config.discoveryFailed) {
        _handoffConfiguredWithAgents = true;
        _sentDiscoveryFailureOnAttachment = false;
        _handoffRetryAttempts = 0;
      } else {
        _sentDiscoveryFailureOnAttachment = true;
      }
      _diagnostics.info(
        'acp.handoff',
        'configured',
        fields: {
          'enabled': config.enabled,
          'agentCount': config.agents.length,
          'autoApprove': config.autoApprove,
        },
      );
    } on Object catch (error) {
      _diagnostics.warning(
        'acp.handoff',
        'configure_failed',
        fields: {'errorType': error.runtimeType},
      );
    }
  }

  /// The bridge sent this session a prompt itself.
  void _onHostPrompt(AcpHostPrompt prompt) => _onRemotePrompt(
    prompt.sessionId,
    [AcpTextContent(prompt.text)],
    requestId: prompt.requestId,
  );

  /// Another device sharing this chat sent the agent a prompt or a steer.
  void _onPeerPrompt(AcpPeerPrompt prompt) => _onRemotePrompt(
    prompt.sessionId,
    prompt.content,
    requestId: prompt.requestId,
    peer: prompt,
  );

  void _onRemotePrompt(
    String sessionId,
    List<AcpContentBlock> content, {
    required Object? requestId,
    AcpPeerPrompt? peer,
  }) {
    if (_disposed || sessionId != _key.acpSessionId) return;
    if (!_historyReplayPublicationHeld) {
      _showRemotePrompt(content, requestId: requestId, peer: peer);
      return;
    }
    // Shown once the conversation has loaded, unless that already has it.
    String? messageId;
    if (content.isNotEmpty && peer?.queueId == null) {
      // The conversation may be here already, and then takes the answer
      // before the prompt is shown. A load that brings it replaces both.
      if (_loadingTimelineBuilder == null) {
        _applyReceivedSessionUpdates();
      } else {
        _applyLoadReplayedTail();
      }
      messageId = _appendRemotePrompt(content, peer);
    }
    if (_heldRemotePrompts.length >= _maxHeldRemotePrompts) {
      // One that is in the conversation needs only its withdrawal looked for.
      final placed = _heldRemotePrompts.indexWhere(
        (prompt) => prompt.messageId != null,
      );
      if (placed < 0) {
        _historyGap = true;
        return;
      }
      final prompt = _heldRemotePrompts.removeAt(placed);
      if (placed < _heldRemotePromptsBeforeLoad) _heldRemotePromptsBeforeLoad--;
      _rememberPeerPrompt(prompt.requestId, prompt.messageId);
    }
    _heldRemotePrompts.add((
      content: content,
      requestId: requestId,
      peer: peer,
      messageId: messageId,
    ));
  }

  /// Puts what the attach replayed ahead of a load into the conversation that
  /// the load may replace.
  void _applyLoadReplayedTail() {
    for (final notification in _loadReplayedTail) {
      _applyUpdateToTimeline(notification, _timelineBuilder);
    }
    _loadReplayedTail.clear();
  }

  /// Keeps which message a withdrawal of [requestId] takes out.
  void _rememberPeerPrompt(Object? requestId, String? messageId) {
    if (requestId == null || messageId == null) return;
    while (_peerPromptMessageIds.length >= _maxPeerPromptMessageIds) {
      _peerPromptMessageIds.remove(_peerPromptMessageIds.keys.first);
    }
    _peerPromptMessageIds[requestId] = messageId;
  }

  String _appendRemotePrompt(
    List<AcpContentBlock> content,
    AcpPeerPrompt? peer,
  ) => peer == null
      ? _timelineBuilder.appendLocalUserPrompt(content)
      // The agent may not have echoed this client's own prompt yet.
      : _timelineBuilder.appendPeerUserPrompt(content);

  /// Whether a prompt that has to wait is queued in the bridge, which sends
  /// it, and not here. Every device sharing the chat then shows the same
  /// queue, and the prompt is sent whether or not a device is attached.
  bool get _usesSharedQueue => _holdsAttachment && attachment.sharesQueue;

  /// Sends the bridge a change to [queued]'s place in its queue. The change
  /// is kept until the bridge answers it, and sent again on a connection
  /// that replaces this one.
  void _queueOp(
    String op,
    _QueuedAcpPrompt queued, {
    AcpJsonMap extra = const <String, Object?>{},
    Completer<bool>? taken,
  }) {
    final ref =
        '${identityHashCode(this).toRadixString(36)}-${_nextQueueOpRef++}';
    final message = <String, Object?>{
      'op': op,
      'ref': ref,
      'sessionId': _key.acpSessionId,
      'id': queued.sharedId,
      ...extra,
    };
    _queueOps[ref] = _PendingQueueOp(message, queued, taken: taken);
    if (_holdsAttachment) attachment.sendQueueOp(message);
  }

  /// Queues [queued] in the bridge, first in line for one it gave up to
  /// steer with.
  void _addToSharedQueue(_QueuedAcpPrompt queued, {bool first = false}) {
    queued
      ..sharedId ??= 'monkeyssh-user-q-${_manager._idempotencyKeyFactory()}'
      ..home = _QueueHome.adding
      ..heldElsewhere = false;
    _queueOp(
      'add',
      queued,
      extra: {
        'prompt': [for (final block in queued.content) block.toJson()],
        if (first) 'first': true,
      },
    );
    // The bridge must not send what is open in the composer.
    if (queued.localMessageId == _state.editingQueuedMessageId) {
      _queueOp('hold', queued);
    }
  }

  /// Hands the prompts waiting here to the bridge's queue, when it keeps
  /// one. A prompt that can go to the agent at once is left for this device
  /// to send, which shows its user how the turn went as it happens.
  void _shareWaitingPrompts() {
    if (!_usesSharedQueue ||
        _disposed ||
        _sharingHold != null ||
        _writingOwnPrompt ||
        _key.acpSessionId.isEmpty ||
        _dispatchHolds > 0 ||
        _historyReplayPublicationHeld ||
        _isActivelyLoadingSession ||
        _state.steeringMessageId != null ||
        !_state.attached ||
        _state.status != AcpConnectionStatus.ready) {
      return;
    }
    // A prompt that was in a bridge's queue goes back in one under its
    // name, whichever device gets there first: after a restart every device
    // that showed it has it here.
    for (final queued in _promptQueue.toList()) {
      if (queued.home == _QueueHome.local && queued.sharedId != null) {
        _addToSharedQueue(queued);
      }
    }
    // Keep new prompts local while pending handoff context is armed or its
    // delivery is still unresolved, so this device prepends the carried
    // context locally (and retains follow-ups locally if the first turn rolls
    // back before any agent output arrives).
    if (_state.pendingHandoffContext != null || _handoffDeliveryInFlight) {
      return;
    }
    final busy =
        _promptActive ||
        _detachedTurnInFlight ||
        _remotePromptCrossedOwnTurn ||
        _crossedRemotePromptChecks > 0;
    if (!busy && !_promptQueue.any((queued) => queued.inBridgeQueue)) return;
    for (final queued in _promptQueue.toList()) {
      if (queued.home == _QueueHome.taken) {
        _addToSharedQueue(queued, first: true);
      } else if (queued.home == _QueueHome.local) {
        _addToSharedQueue(queued);
      }
    }
  }

  /// The bridge answered a change this chat made to its queue.
  void _onQueueReply(AcpQueueReply reply) {
    final pending = _queueOps.remove(reply.ref);
    if (pending == null || _disposed) return;
    final queued = pending.queued;
    switch (pending.op) {
      case 'add':
        // One the bridge has sent since is in the conversation, and is
        // answered when its turn ends.
        if (queued.home != _QueueHome.adding ||
            !_promptQueue.contains(queued)) {
          return;
        }
        if (reply.ok) {
          queued.home = _QueueHome.bridge;
        } else if (reply.reason == 'gone') {
          // It was queued before, and has been sent or cancelled since.
          _sharedPromptLeft(queued, sent: true);
          _update((s) => s.copyWith(timeline: _timelineBuilder.snapshot()));
        } else {
          // The bridge has no room for it. It goes back to whoever queued
          // it, as a prompt this device had no room for does: sent from
          // here it could cross one the bridge sends.
          if (_promptQueue.remove(queued)) {
            _queuedPromptBytes -= queued.encodedBytes;
          }
          final timeline = _timelineBuilder.removeLocalUserPrompt(
            queued.localMessageId,
          );
          _update(
            (s) => s.copyWith(
              timeline: timeline,
              clearEditingQueuedMessageId:
                  s.editingQueuedMessageId == queued.localMessageId,
            ),
          );
          if (!queued.completer.isCompleted) {
            queued.completer.completeError(const AcpPromptQueueFullException());
          }
        }
      case 'remove':
        _sharedRemoved.remove(queued.sharedId);
      case 'replace':
        queued.replacing = false;
      case 'hold':
        if (!reply.ok &&
            _state.editingQueuedMessageId == queued.localMessageId) {
          // Another device is editing it, or it has been sent.
          queued.holdRefused = true;
          _update((s) => s.copyWith(clearEditingQueuedMessageId: true));
        }
      case 'take':
        if (reply.ok) queued.home = _QueueHome.taken;
        if (pending.taken case final taken? when !taken.isCompleted) {
          taken.complete(reply.ok);
        }
    }
  }

  /// The bridge said what waits in this session's queue.
  void _onSharedQueue(AcpSharedQueue queue) {
    if (_disposed ||
        queue.sessionId != _key.acpSessionId ||
        !_usesSharedQueue) {
      return;
    }
    final known = {for (final queued in _promptQueue) ?queued.sharedId: queued};
    final listed = <_QueuedAcpPrompt>[];
    var changed = false;
    for (final prompt in queue.prompts) {
      if (_sharedRemoved.contains(prompt.id)) continue;
      var queued = known[prompt.id];
      if (queued == null) {
        // Without its content there is nothing to show.
        final content = prompt.content;
        if (content == null) continue;
        final encodedBytes = content.fold<int>(
          0,
          (total, block) => total + approximateContentBlockBytes(block),
        );
        queued = _QueuedAcpPrompt(
          content: content,
          localMessageId: prompt.id,
          idempotencyKey: _manager._idempotencyKeyFactory(),
          encodedBytes: encodedBytes,
          sharedId: prompt.id,
          home: _QueueHome.bridge,
        );
        // Nobody here asked for its result.
        queued.completer.future.ignore();
        _timelineBuilder.adoptQueuedUserPrompt(prompt.id, content);
        _queuedPromptBytes += encodedBytes;
        _promptQueue.addLast(queued);
        changed = true;
      } else {
        if (prompt.content case final content?
            when !queued.replacing &&
                !const ListEquality<AcpContentBlock>().equals(
                  content,
                  queued.content,
                )) {
          // Another device edited it.
          final encodedBytes = content.fold<int>(
            0,
            (total, block) => total + approximateContentBlockBytes(block),
          );
          _queuedPromptBytes += encodedBytes - queued.encodedBytes;
          queued
            ..content = content
            ..encodedBytes = encodedBytes
            ..idempotencyKey = _manager._idempotencyKeyFactory();
          _timelineBuilder.replaceQueuedUserPrompt(
            queued.localMessageId,
            content,
          );
          changed = true;
        }
        queued.home = _QueueHome.bridge;
      }
      queued.heldElsewhere = prompt.heldElsewhere;
      listed.add(queued);
    }
    // What the bridge no longer lists was cancelled or taken on another
    // device. One it sent left this queue when the bridge said so.
    final listedSet = listed.toSet();
    var editingLeft = false;
    for (final queued in _promptQueue.toList()) {
      if (queued.home != _QueueHome.bridge || listedSet.contains(queued)) {
        continue;
      }
      editingLeft =
          editingLeft || queued.localMessageId == _state.editingQueuedMessageId;
      _sharedPromptLeft(queued);
      changed = true;
    }
    // What waits here goes first, then the bridge's queue in its order,
    // then what the bridge has yet to say it has.
    final order = [
      ..._promptQueue.where((queued) => !queued.inBridgeQueue),
      ...listed,
      ..._promptQueue.where(
        (queued) =>
            queued.home == _QueueHome.adding && !listedSet.contains(queued),
      ),
    ];
    if (!const ListEquality<_QueuedAcpPrompt>(IdentityEquality())
        .equals(order, _promptQueue.toList())) {
      _promptQueue
        ..clear()
        ..addAll(order);
      _timelineBuilder.reorderQueuedUserPrompts([
        for (final queued in order) queued.localMessageId,
      ]);
      changed = true;
    }
    if (!changed) return;
    _update(
      (s) => s.copyWith(
        timeline: _timelineBuilder.snapshot(),
        clearEditingQueuedMessageId: editingLeft,
      ),
    );
  }

  /// Takes out of this chat's queue a prompt that left the bridge's without
  /// the bridge sending it here: another device cancelled it, or took it to
  /// steer with. With [sent] it was sent, and its turn ran unseen. The
  /// caller publishes the timeline.
  void _sharedPromptLeft(_QueuedAcpPrompt queued, {bool sent = false}) {
    if (_promptQueue.remove(queued)) {
      _queuedPromptBytes -= queued.encodedBytes;
    }
    _timelineBuilder.removeLocalUserPrompt(queued.localMessageId);
    if (queued.completer.isCompleted) return;
    if (sent) {
      queued.completer.complete(
        const AcpPromptResult(stopReason: AcpStopReason('unknown')),
      );
    } else {
      queued.completer.completeError(const AcpQueuedPromptCancelledException());
    }
  }

  /// The bridge said how the turn of a prompt it sent from its queue ended.
  /// No response for that prompt arrives here, so this is what ends the turn
  /// in this chat, and what answers the device that queued the prompt.
  void _onQueueDone(AcpQueueDone done) {
    if (_disposed || done.sessionId != _key.acpSessionId) return;
    final turn = _bridgeTurns.remove(done.requestId);
    if (turn == null) {
      // The bridge sent it before this chat attached.
      if (!done.busy) _onAnswerTo(done.requestId);
      return;
    }
    AcpPromptResult? result;
    AcpRemoteException? failure;
    if (done.error case final error?) {
      final code = error['code'];
      final message = error['message'];
      final text = message is String && message.isNotEmpty
          ? message
          : 'The agent reported an error.';
      if (code == acpRequestCancelledErrorCode) {
        // The turn was cancelled: it ends like a `cancelled` stop.
        result = const AcpPromptResult(stopReason: AcpStopReason.cancelled);
      } else {
        failure = AcpRemoteException(
          code: code is int ? code : -32603,
          message: text,
          data: error['data'],
        );
      }
    } else {
      result = AcpPromptResult.fromJson(done.result!);
    }
    final current = !_promptActive && _activeTurnToken == turn.turnToken;
    // The chat shows the turn as running until here, unless a steer the
    // bridge counts is still in flight, or the bridge's status said first
    // that nothing is.
    final running = current && _detachedTurnInFlight && !done.busy;
    final justEnded =
        current &&
        !_detachedTurnInFlight &&
        _state.promptStatus == AcpPromptStatus.idle;
    _applyReceivedSessionUpdates();
    final peerModelChange = _peerPromptModelChanges.remove(done.requestId);
    final turnModelChange = turn.modelChange ?? peerModelChange;
    final queued = turn.queued;
    if (result != null) {
      final slashCommand = queued == null
          ? null
          : acpLeadingSlashCommand(queued.content);
      final resetSucceeded =
          slashCommand != null &&
          kAcpHandoffFreshSlashCommands.contains(slashCommand) &&
          result.stopReason != AcpStopReason.cancelled;
      if (running) {
        _stopDetachedTurnMonitor();
        final timeline = _endPromptTurn();
        final resetAfterOrder = resetSucceeded
            ? timeline.entries.lastOrNull?.order
            : null;
        _update(
          (s) => s.copyWith(
            backgroundWork: _effectiveBackgroundWork(),
            timeline: timeline,
            promptStatus: AcpPromptStatus.idle,
            lastStopReason: result!.stopReason,
            lastTurnUsage: result.usage,
            clearLastTurnUsage: result.usage == null,
            handoffContextResetAfterOrder: resetAfterOrder,
            plan: resetSucceeded ? const <AcpPlanEntry>[] : null,
            lastActivityAt: _clock(),
          ),
        );
      } else if (justEnded) {
        final resetAfterOrder = resetSucceeded
            ? _timelineBuilder.snapshot().entries.lastOrNull?.order
            : null;
        _update(
          (s) => s.copyWith(
            lastStopReason: result!.stopReason,
            lastTurnUsage: result.usage,
            clearLastTurnUsage: result.usage == null,
            handoffContextResetAfterOrder: resetAfterOrder,
            plan: resetSucceeded ? const <AcpPlanEntry>[] : null,
          ),
        );
      } else if (resetSucceeded) {
        final resetAfterOrder = _timelineBuilder
            .snapshot()
            .entries
            .lastOrNull
            ?.order;
        _update(
          (s) => s.copyWith(
            handoffContextResetAfterOrder: resetAfterOrder,
            plan: const <AcpPlanEntry>[],
          ),
        );
      }
      if (queued != null && !queued.completer.isCompleted) {
        queued.completer.complete(result);
      }
    } else {
      // Once the agent may have acted on the prompt it stays in the
      // conversation above that output. One it refused outright comes out.
      final refused = _rootOutputRevision == turn.outputAtDispatch;
      final messageId = turn.messageId;
      final rollbackModel = refused && turnModelChange != null;
      if (rollbackModel) turnModelChange.removeMarkers(_timelineBuilder);
      final timeline = refused && messageId != null
          ? _timelineBuilder.removeLocalUserPrompt(messageId)
          : _timelineBuilder.snapshot();
      final mapped = _mapPromptError(failure!);
      if (running || justEnded) {
        if (running) _stopDetachedTurnMonitor();
        _backgroundWork.endAgentTurn();
        final restoreModel =
            rollbackModel && _state.activeModel == turnModelChange.activeModel;
        _update(
          (s) => s.copyWith(
            backgroundWork: _effectiveBackgroundWork(),
            status: mapped.kind.requiresAuthentication
                ? AcpConnectionStatus.authenticationRequired
                : s.status,
            pendingAuthentication: mapped.kind.requiresAuthentication,
            promptStatus: AcpPromptStatus.idle,
            activeModel: restoreModel ? turnModelChange.previousModel : null,
            clearActiveModel:
                restoreModel && turnModelChange.previousModel == null,
            error: mapped,
            timeline: timeline,
          ),
          syncActiveModel: !restoreModel,
        );
      } else if (refused) {
        final restoreModel =
            rollbackModel && _state.activeModel == turnModelChange.activeModel;
        _update(
          (s) => s.copyWith(
            activeModel: restoreModel ? turnModelChange.previousModel : null,
            clearActiveModel:
                restoreModel && turnModelChange.previousModel == null,
            timeline: timeline,
          ),
          syncActiveModel: !restoreModel,
        );
      }
      if (queued != null && !queued.completer.isCompleted) {
        queued.completer.completeError(
          refused ? failure : AcpPromptFailedMidTurnException(failure),
        );
      }
    }
    if (running) {
      _scheduleRecentPersistence();
      unawaited(_drainPromptQueue());
    }
  }

  /// Answers the prompts whose turns the bridge will not report here: the
  /// connection that would carry the report is gone.
  void _settleBridgeTurns() {
    final turns = _bridgeTurns.values.toList();
    _bridgeTurns.clear();
    _peerPromptModelChanges.clear();
    _crossedRemotePromptMessageId = null;
    for (final turn in turns) {
      final queued = turn.queued;
      if (queued != null && !queued.completer.isCompleted) {
        queued.completer.complete(
          const AcpPromptResult(stopReason: AcpStopReason('unknown')),
        );
      }
    }
  }

  /// Sends again, on a connection that replaced the one they were written
  /// to, the changes the bridge has not answered. It takes each twice
  /// without harm, except a `take`: the prompt may be gone from the queue
  /// with nobody steering, so it is queued again, first in line, unless the
  /// bridge sent it meanwhile.
  void _resendQueueOps() {
    if (!_usesSharedQueue) return;
    // Replaying an unanswered add (or recovering a take) can send a prompt.
    // Preserve operation order until the last verification hold is released.
    if (_dispatchHolds > 0) {
      _queueResendDeferred = true;
      return;
    }
    for (final MapEntry(key: ref, value: pending)
        in _queueOps.entries.toList()) {
      if (pending.op != 'take') {
        attachment.sendQueueOp(pending.message);
        continue;
      }
      _queueOps.remove(ref);
      if (pending.taken case final taken? when !taken.isCompleted) {
        taken.complete(false);
      }
      if (_promptQueue.contains(pending.queued)) {
        _addToSharedQueue(pending.queued, first: true);
      }
    }
    // The bridge drops the hold of a device that was away too long, and
    // does not say so: the prompt open in the composer is held again.
    final editing = _state.editingQueuedMessageId;
    final edited = editing == null
        ? null
        : _promptQueue.firstWhereOrNull((p) => p.localMessageId == editing);
    if (edited != null &&
        edited.home == _QueueHome.bridge &&
        !_queueOps.values.any(
          (pending) => pending.op == 'hold' && pending.queued == edited,
        )) {
      _queueOp('hold', edited);
    }
  }

  /// Takes up the queue of the bridge this chat is now attached to.
  void _adoptSharedQueue() {
    final bridge = attachment.bridgeKey.value;
    if (_sharedQueueBridge == bridge) {
      // What this bridge said before the chat was listening, then what it
      // has yet to hear from here.
      if (attachment.client.sharedQueueFor(_key.acpSessionId)
          case final queue?) {
        _onSharedQueue(queue);
      }
      _resendQueueOps();
      return;
    }
    // Another bridge has none of this chat's queued prompts, and answers
    // nothing asked of the last.
    _sharedQueueBridge = bridge;
    for (final pending in _queueOps.values) {
      if (pending.taken case final taken? when !taken.isCompleted) {
        taken.complete(false);
      }
    }
    _queueOps.clear();
    _sharedRemoved.clear();
    _settleBridgeTurns();
    for (final queued in _promptQueue) {
      // Queued in this bridge once the session is ready: see
      // [_shareWaitingPrompts].
      if (queued.inBridgeQueue) queued.home = _QueueHome.local;
      queued
        ..heldElsewhere = false
        ..replacing = false
        ..holdRefused = false;
    }
  }

  /// The agent declined a steer another device sent, or never got its prompt
  /// or steer. That device keeps it to send again, which is announced when
  /// it is sent.
  void _onPeerPromptWithdrawn(AcpPeerPromptWithdrawn withdrawn) {
    if (_disposed || withdrawn.sessionId != _key.acpSessionId) return;
    final held = _heldRemotePrompts.indexWhere(
      (prompt) => prompt.requestId == withdrawn.requestId,
    );
    if (held >= 0) {
      final prompt = _heldRemotePrompts.removeAt(held);
      if (held < _heldRemotePromptsBeforeLoad) _heldRemotePromptsBeforeLoad--;
      if (prompt.messageId case final messageId?) {
        _timelineBuilder.removeLocalUserPrompt(messageId);
      }
      return;
    }
    final messageId = _peerPromptMessageIds.remove(withdrawn.requestId);
    final peerModelChange = _peerPromptModelChanges.remove(withdrawn.requestId);
    final bridgeTurn = _bridgeTurns.remove(withdrawn.requestId);
    final modelChange = peerModelChange ?? bridgeTurn?.modelChange;
    final queued = bridgeTurn?.queued;
    if (messageId != null && _crossedRemotePromptMessageId == messageId) {
      _crossedRemotePromptMessageId = null;
    }
    if (messageId == null && modelChange == null) return;
    _applyReceivedSessionUpdates();
    modelChange?.removeMarkers(_timelineBuilder);
    var timeline = messageId != null
        ? _timelineBuilder.removeLocalUserPrompt(messageId)
        : _timelineBuilder.snapshot();
    if (queued != null && !_promptQueue.contains(queued)) {
      // The bridge could not send it, so it is first in its queue again.
      queued.home = _QueueHome.bridge;
      _promptQueue.addFirst(queued);
      _queuedPromptBytes += queued.encodedBytes;
      _timelineBuilder
        ..adoptQueuedUserPrompt(queued.localMessageId, queued.content)
        ..reorderQueuedUserPrompts([
          for (final item in _promptQueue) item.localMessageId,
        ]);
      timeline = _timelineBuilder.snapshot();
    }
    // A conversation still loading is published when it has loaded.
    if (_historyReplayPublicationHeld) return;
    final restoreModel =
        modelChange != null && _state.activeModel == modelChange.activeModel;
    _update(
      (s) => s.copyWith(
        activeModel: restoreModel ? modelChange.previousModel : null,
        clearActiveModel: restoreModel && modelChange.previousModel == null,
        timeline: timeline,
      ),
      syncActiveModel: !restoreModel,
    );
  }

  /// Starts holding the conversation's publication while it loads.
  void _holdHistoryReplayPublication() {
    if (_historyReplayPublicationHeld) return;
    _historyReplayPublicationHeld = true;
    _heldRemotePrompts.clear();
    _heldRemotePromptsBeforeLoad = 0;
  }

  /// A load of the conversation was answered, or its replay ended.
  void _noteHistoryLoadAnswered() {
    if (_historyReplayPublicationHeld) {
      _heldRemotePromptsBeforeLoad = _heldRemotePrompts.length;
    }
  }

  /// Shows the prompts from elsewhere that came while the conversation loaded.
  void _showHeldRemotePrompts() {
    if (_heldRemotePrompts.isEmpty ||
        _disposed ||
        _historyReplayPublicationHeld) {
      return;
    }
    final held = List.of(_heldRemotePrompts);
    final beforeLoad = _heldRemotePromptsBeforeLoad;
    _heldRemotePrompts.clear();
    _heldRemotePromptsBeforeLoad = 0;
    // A load replays the prompts the agent had when it answered, so only a
    // prompt announced before the load's answer can be among them. It is
    // announced before the agent names it, which leaves its text to find it
    // by: the load has that prompt, and the ones before it, when its last
    // one reads the same.
    var firstNew = 0;
    final loaded = beforeLoad == 0
        ? null
        : _timelineBuilder
              .snapshot()
              .entries
              .whereType<AcpMessageEntry>()
              .where(
                (entry) => entry.role == AcpMessageRole.user && !entry.queued,
              )
              .lastOrNull;
    if (loaded != null) {
      final loadedText = _promptText(loaded.content);
      for (var index = beforeLoad - 1; index >= 0; index--) {
        if (loadedText.isNotEmpty &&
            _promptText(held[index].content) == loadedText) {
          firstNew = index + 1;
          break;
        }
      }
    }
    var shown = false;
    for (final (index, prompt) in held.indexed) {
      final placed = prompt.messageId;
      // The load has what the host asked before it was answered, though it
      // may read differently there.
      if ((placed == null || !_timelineBuilder.hasUserMessage(placed)) &&
          (index < firstNew || (index < beforeLoad && prompt.peer == null))) {
        continue;
      }
      shown = true;
      _showRemotePrompt(
        prompt.content,
        requestId: prompt.requestId,
        peer: prompt.peer,
        appendedId: prompt.messageId,
      );
    }
    if (shown) return;
    // The conversation shows them all; the turn they started may still run.
    _remotePromptCrossedOwnTurn = true;
    unawaited(_followCrossedRemotePrompt());
  }

  static String _promptText(List<AcpContentBlock> content) =>
      content.whereType<AcpTextContent>().map((block) => block.text).join();

  /// Shows a prompt this client did not send, and treats the agent as
  /// working until the bridge reports no turn in flight. The response to
  /// [requestId] only brings that check forward. [peer] is set for a prompt
  /// from another device, and left out for one the bridge sent. A withdrawal
  /// names [requestId].
  /// [appendedId] is the message it already has in the conversation, unless a
  /// load has replaced that since.
  void _showRemotePrompt(
    List<AcpContentBlock> content, {
    required Object? requestId,
    AcpPeerPrompt? peer,
    String? appendedId,
  }) {
    _startedEmptyWithoutHistory = false;
    _loadedHistoryCleanly = false;
    _applyReceivedSessionUpdates();
    final ownTurnRunning = _promptActive;
    var messageId =
        appendedId != null && _timelineBuilder.hasUserMessage(appendedId)
        ? appendedId
        : null;
    final turnModelChange =
        !ownTurnRunning && _state.promptStatus == AcpPromptStatus.idle
        ? _beginTurnModel(recordChange: true, beforeMessageId: messageId)
        : null;
    // A prompt the bridge sent from its queue leaves this chat's queue for
    // the conversation, as this chat has it: the notice leaves out a block
    // too large for it.
    final queueId = peer?.queueId;
    final queued = queueId == null
        ? null
        : _promptQueue.firstWhereOrNull((item) => item.sharedId == queueId);
    if (queued != null) {
      _promptQueue.remove(queued);
      _queuedPromptBytes -= queued.encodedBytes;
      if (_timelineBuilder.markPeerUserPromptSent(
        queued.localMessageId,
        queued.content,
      )) {
        messageId = queued.localMessageId;
      }
    }
    // A prompt whose blocks were all too large to announce has nothing to
    // show, and its turn runs all the same.
    if (messageId == null && content.isNotEmpty) {
      messageId = _appendRemotePrompt(content, peer);
    }
    _rememberPeerPrompt(requestId, messageId);
    if (requestId != null && turnModelChange != null) {
      while (_peerPromptModelChanges.length >= _maxPeerPromptMessageIds) {
        _peerPromptModelChanges.remove(_peerPromptModelChanges.keys.first);
      }
      _peerPromptModelChanges[requestId] = turnModelChange;
    }
    if (!ownTurnRunning) _activeTurnToken++;
    if (queueId != null && requestId != null) {
      // The bridge says how its turn ended: see [_onQueueDone].
      while (_bridgeTurns.length >= _maxBridgeTurns) {
        _bridgeTurns.remove(_bridgeTurns.keys.first);
      }
      _bridgeTurns[requestId] = _BridgeTurn(
        sharedId: queueId,
        messageId: messageId,
        outputAtDispatch: _rootOutputRevision,
        turnToken: _activeTurnToken,
        queued: queued,
        modelChange: turnModelChange,
      );
    }
    _update(
      (s) => s.copyWith(
        activeModel: turnModelChange?.activeModel,
        promptStatus: AcpPromptStatus.streaming,
        activeTurnToken: _activeTurnToken,
        clearLastStopReason: true,
        lastActivityAt: _clock(),
        timeline: _timelineBuilder.snapshot(),
        promptSuggestions: const <AcpPromptSuggestion>[],
        // It can no longer be changed.
        clearEditingQueuedMessageId:
            queued != null && s.editingQueuedMessageId == queued.localMessageId,
      ),
    );
    // This client's own turn ends with its response. The prompt may have
    // steered that turn or started one that outlasts it, which is looked
    // for once the response is in.
    if (ownTurnRunning) {
      _remotePromptCrossedOwnTurn = true;
      _crossedRemotePromptMessageId ??= messageId;
      return;
    }
    // Only the answers to these say that what runs now may be over. Another
    // could come before the bridge counts this prompt, or while its answer
    // from before the prompt is on the way. A turn joined midway may still
    // run with this one, and any answer may be its.
    final requests = _detachedTurnInFlight ? _detachedTurnRequests : <Object>{};
    final answered = _answeredRequests.remove(requestId);
    if (requests != null && requestId != null && !answered) {
      if (requests.length >= _maxDetachedTurnRequests) {
        requests.remove(requests.first);
      }
      requests.add(requestId);
    }
    _startDetachedTurnMonitor(refreshSetup: false);
    _detachedTurnRequests = requests;
    // Whoever shows the prompts held back acts on it after the last of them.
    _turnEndHinted = answered;
  }

  /// After one of this client's own turns ended: keeps the agent shown as
  /// working, and the queued prompts waiting, when a prompt from outside,
  /// which arrived during it, still has a turn in flight.
  Future<void> _followCrossedRemotePrompt() async {
    // Another of this client's turns may have started; it ends here too.
    if (_promptActive) return;
    if (!_remotePromptCrossedOwnTurn) {
      _fillHistoryGap();
      return;
    }
    _remotePromptCrossedOwnTurn = false;
    final crossedMessageId = _crossedRemotePromptMessageId;
    _crossedRemotePromptMessageId = null;
    final watched = attachment;
    bool usable() =>
        !_disposed &&
        identical(attachment, watched) &&
        _holdsAttachment &&
        _state.attached &&
        !_promptActive &&
        !_detachedTurnInFlight;
    if (!usable()) return;
    // The monitor asks again when the bridge does not answer.
    var turnInFlight = true;
    _crossedRemotePromptChecks++;
    _turnEndHinted = false;
    try {
      final status = await watched.readStatus();
      // Another chat on this bridge may be busy; that is not this one's.
      turnInFlight = status.hasTurnInFlightFor(_key.acpSessionId);
    } on Object {
      // Treated as a turn in flight.
    } finally {
      _crossedRemotePromptChecks--;
    }
    if (!usable()) return;
    if (!turnInFlight) {
      _turnEndHinted = false;
      // The prompt marked the chat busy. This client's turn may have
      // reported its end before that, with nothing left to clear it.
      if (_state.promptStatus == AcpPromptStatus.streaming) {
        _update(
          (s) => s.copyWith(
            promptStatus: AcpPromptStatus.idle,
            lastActivityAt: _clock(),
          ),
        );
      }
      _fillHistoryGap();
      unawaited(_drainPromptQueue());
      return;
    }
    _activeTurnToken++;
    final turnModelChange = _beginTurnModel(
      recordChange: true,
      beforeMessageId: crossedMessageId,
    );
    _update(
      (s) => s.copyWith(
        activeModel: turnModelChange.activeModel,
        promptStatus: AcpPromptStatus.streaming,
        activeTurnToken: _activeTurnToken,
        clearLastStopReason: true,
        lastActivityAt: _clock(),
        timeline: turnModelChange.hasMarkers
            ? _timelineBuilder.snapshot()
            : null,
      ),
    );
    final hinted = _turnEndHinted;
    _startDetachedTurnMonitor(refreshSetup: false);
    if (hinted) _onTurnEndHint();
  }

  void _applyWorkspaceNotice(String? notice) {
    final current = _state.warning;
    final ownsWarning =
        current != null &&
        current.kind == AcpSessionErrorKind.unsupportedCapability &&
        current.message == _workspaceNotice;
    _workspaceNotice = notice;
    if (notice == null) {
      if (ownsWarning) _update((state) => state.copyWith(clearWarning: true));
      return;
    }
    // Never displace a more important warning such as history loss.
    if (current != null && !ownsWarning) return;
    _update(
      (state) => state.copyWith(
        warning: AcpSessionError(
          kind: AcpSessionErrorKind.unsupportedCapability,
          message: notice,
        ),
      ),
    );
  }

  /// Acquires a lease on [target], making it this controller's attachment.
  ///
  /// A different attachment starts with fresh liveness. Resetting here, before
  /// any of its notifications (including the bridge's attach snapshot of
  /// children that are still running, or updates read with `session/new`),
  /// means session setup never has to clear what it just confirmed.
  void _acquireLease(_BridgeAttachment target) {
    _historyGapTried = false;
    _lossyHistoryLoads = 0;
    if (!identical(_liveActivityAttachment, target)) {
      // The first lease is taken before any state exists.
      final previous = _liveActivityAttachment;
      _liveActivityAttachment = target;
      if (previous != null &&
          (_state.childStates.isNotEmpty ||
              _state.childUsages.isNotEmpty ||
              _state.liveTools.isNotEmpty ||
              _state.promptSuggestions.isNotEmpty)) {
        _state = _state.copyWith(
          childStates: const {},
          childUsages: const {},
          liveTools: const {},
          promptSuggestions: const <AcpPromptSuggestion>[],
        );
      }
    }
    attachment = target;
    target.retain();
    _attachmentLease = Object();
    // Before the attachment connects, when it is new, so its hello says so.
    target.setOpenSession(this, _openSessionId);
  }

  // The session this controller shows, once it has a name.
  String? _openSessionId;

  /// Names the session this controller shows, and tells the bridge this
  /// device has it open.
  void _setOpenSessionId(String sessionId) {
    _openSessionId = sessionId;
    if (_holdsAttachment) attachment.setOpenSession(this, sessionId);
  }

  /// Releases this controller's lease exactly once, if it holds one.
  ///
  /// Returns whether releasing dropped the attachment's last lease (closing
  /// the local transport). A controller that already released (for example a
  /// detached original) never decrements the count again. See
  /// [_BridgeAttachment.release] for the meaning of [permanent].
  Future<bool> _releaseLease({bool permanent = false}) async {
    if (!_holdsAttachment) return false;
    _resetHandoffAttachmentState();
    _attachmentLease = null;
    return _manager._releaseAttachment(
      attachment,
      permanent: permanent,
      holder: this,
    );
  }

  /// Opens the session: initializes the connection and creates/loads/resumes
  /// the ACP session capability-adaptively.
  Future<AcpSessionKey> open({
    required bool requestAntigravityEdits,
    required _BackgroundAttach? background,
    required bool Function()? cancelled,
    required int hostId,
    required String providerId,
    required String bridgeId,
    required String? existingSessionId,
    String? restartMode,
    MonkeyMuxAcpBridgeMetadata? liveBridge,
    AcpAuthenticationChooser? chooseAuthentication,
    AcpTimelineBuilder? fallbackTranscript,
  }) async {
    if (fallbackTranscript != null) {
      // Reserve the local message IDs without inheriting any queued input.
      _timelineBuilder.retainPendingPromptsFrom(
        fallbackTranscript,
        pendingMessageIds: const {},
      );
    }
    final now = _clock();
    // Provisional key until the real session id is known.
    _key = AcpSessionKey.of(
      hostId: hostId,
      providerId: providerId,
      bridgeId: bridgeId,
      acpSessionId: existingSessionId ?? '',
    );
    _state = AcpSessionState(
      key: _key,
      providerLabel: _providerLabel,
      cwd: _cwd,
      status: AcpConnectionStatus.connecting,
      permissionPolicy: _permissionPolicy,
      pendingHandoffContext: _initialPendingHandoffContext,
      createdAt: now,
      lastActivityAt: now,
    );
    // Joining a chat whose turn is running sends the agent nothing, so the
    // bridge hears of this chat here.
    if (existingSessionId != null) {
      _setOpenSessionId(existingSessionId);
      _syncPermissionPolicies();
      _syncAllowedRoots();
    }

    final reattachingLiveBridge =
        existingSessionId != null && liveBridge != null;
    var modeToRestore =
        restartMode ??
        (requestAntigravityEdits && existingSessionId != null
            ? 'accept-edits'
            : null);
    // Do not publish the temporary local Ask to the bridge as a user
    // override while a recovered mode is waiting for confirmation.
    _awaitingRecoveryMode = reattachingLiveBridge && requestAntigravityEdits;
    // A fork may be busy while the parent is no longer loaded. In that
    // case require an exact load or resume, never a new conversation.
    final userInitiatedResume = background?.userInitiated == true;
    var reattachingActiveTurn = false;
    final holdHistoryReplay = existingSessionId != null;
    _needsInitialHistory = holdHistoryReplay;
    _historyRestoreUnavailable = false;
    _startedEmptyWithoutHistory = false;
    _loadedHistoryCleanly = false;
    _fellBackToFreshSession = false;
    if (holdHistoryReplay) _holdHistoryReplayPublication();
    if (existingSessionId == null) {
      attachment.client.holdRoutingForSessionSetup();
    }
    _setupStatus = AcpConnectionStatus.initializing;
    try {
      _subscribeTransport();
      if (reattachingLiveBridge) {
        // The MonkeyMux writer handshake can immediately replay notifications.
        // Subscribe before initialize so process-restart reattachment loses none.
        _subscribeSessionNotifications();
      }

      AcpInitializeResult init;
      final initialize = Stopwatch()..start();
      try {
        _update((s) => s.copyWith(status: AcpConnectionStatus.initializing));
        init = await attachment.ensureInitialized();
      } on Object catch (error) {
        if (holdHistoryReplay) _historyReplayPublicationHeld = false;
        throw _LaunchException(_key, _mapClientError(error));
      }
      if (existingSessionId != null) {
        unawaited(_configureHandoff());
      }

      _diagnostics.info(
        'acp.session',
        'initialize_complete',
        fields: {
          'durationMs': initialize.elapsedMilliseconds,
          'reconnect': existingSessionId != null,
        },
      );
      _update(
        (s) => s.copyWith(initialization: init, authMethods: init.authMethods),
      );
      _noteAuthAndModelProviders();
      _syncPermissionPolicies();
      _syncAllowedRoots();
      if (reattachingLiveBridge) _subscribeCapabilityRequests();

      // For an existing session, the id is already known, so subscribe to session
      // updates BEFORE issuing session/load or session/resume. History replay is
      // emitted while the load RPC is still in flight; subscribing first ensures
      // those replayed updates are retained rather than dropped.
      if (existingSessionId != null && !reattachingLiveBridge) {
        _subscribeSessionStreams();
      }

      // A provider can announce a child or a plan in the same transport read as
      // the session/new response, before its Future publishes the new root ID.
      final earlyUpdates = <(AcpSessionNotification, int)>[];
      var earlyBytes = 0;
      final earlySubscription =
          existingSessionId != null && !_fallbackToFreshSessionOnMissing
          ? null
          : attachment.client.connection.notifications.listen((event) {
              if (event.method != 'session/update' ||
                  earlyBytes > acpJsonRpcDefaultMaxFrameBytes) {
                return;
              }
              if (existingSessionId != null && !_fellBackToFreshSession) {
                return;
              }
              final params = AcpJson.object(event.params);
              if (params == null) return;
              final notification = AcpSessionNotification.fromJson(
                params,
                isReplay: event.isReplay,
              );
              if (existingSessionId != null &&
                  notification.sessionId == existingSessionId) {
                return;
              }
              earlyBytes += utf8.encode(jsonEncode(params)).length;
              if (earlyUpdates.length >= 256) {
                earlyBytes = acpJsonRpcDefaultMaxFrameBytes + 1;
              }
              if (earlyBytes <= acpJsonRpcDefaultMaxFrameBytes) {
                earlyUpdates.add((
                  notification,
                  attachment.client.receivedRequestCount,
                ));
              }
            });
      late final String resolvedSessionId;
      try {
        // A shared recovery attach waits for the first client to start
        // loading or disconnect. The pre-attach list cannot tell which won.
        final recovering =
            reattachingLiveBridge &&
            (liveBridge.recoveryPending ||
                (liveBridge.recoveryMode != null && modeToRestore != null));
        var setupBridge = liveBridge;
        if (recovering) {
          setupBridge = await _restoredBridgeForSetup(
            existingSessionId,
            cancelled,
          );
          // Only the first loader may apply a saved mode. A second device
          // can finish attaching after that loader has selected Ask.
          final ownsLoad =
              (setupBridge.recoveryPending && setupBridge.sessionId == null) ||
              (setupBridge.sessionId == existingSessionId &&
                  modeToRestore != null &&
                  setupBridge.recoveryMode == modeToRestore);
          if (!ownsLoad ||
              !setupBridge.reportsSession(existingSessionId) ||
              setupBridge.clientCount > 1 ||
              setupBridge.recoveryMode != liveBridge.recoveryMode ||
              setupBridge.permissionPolicy == AcpPermissionPolicy.readOnly ||
              (requestAntigravityEdits &&
                  setupBridge.permissionPolicy == AcpPermissionPolicy.ask)) {
            modeToRestore = null;
          } else if (modeToRestore != null &&
              setupBridge.recoveryMode == modeToRestore &&
              setupBridge.permissionPolicy ==
                  AcpPermissionPolicy.autoAcceptEdits) {
            _loadRecoveryMode = modeToRestore;
          }
        }
        final exact = userInitiatedResume || recovering;
        final requireLoad =
            exact &&
            existingSessionId != null &&
            setupBridge != null &&
            !setupBridge.reportsSession(existingSessionId);
        reattachingActiveTurn =
            existingSessionId != null &&
            setupBridge != null &&
            !requireLoad &&
            (exact
                ? setupBridge.hasTurnInFlightFor(existingSessionId)
                : setupBridge.inFlightTurnCount > 0);
        if (requireLoad &&
            !init.agentCapabilities.loadSession &&
            !init.agentCapabilities.session.resume) {
          throw const AcpUnsupportedCapabilityException('session/load');
        }
        resolvedSessionId = reattachingActiveTurn
            ? existingSessionId
            : await _establishSessionWithSignIn(
                existingSessionId,
                init,
                chooseAuthentication,
                restartMode: modeToRestore,
                liveBridge: setupBridge,
                cancelled: cancelled,
                mustLoad: requireLoad || recovering,
              );
        if (!reattachingActiveTurn) {
          reattachingActiveTurn = _joinedRunningTurn;
        }
        if (reattachingActiveTurn) {
          try {
            await _joinRunningTurn(cancelled);
          } on _LaunchException {
            rethrow;
          } on Object catch (error) {
            throw _LaunchException(_key, _mapClientError(error));
          }
        }
        if (holdHistoryReplay) {
          await _drainHistoryReplayNotifications();
          if (fallbackTranscript != null &&
              resolvedSessionId == existingSessionId) {
            _timelineBuilder.retainConversationIfEmpty(fallbackTranscript);
          }
          _applyHistoryUnavailableWarningIfNeeded();
        }
        if (existingSessionId != null &&
            !reattachingActiveTurn &&
            !_fellBackToFreshSession &&
            _loadedHistoryCleanly &&
            !_historyRestoreUnavailable &&
            _timelineBuilder.snapshot().isEmpty &&
            !_timelineBuilder.snapshot().overflowed) {
          _startedEmptyWithoutHistory = true;
        }
        if (earlyBytes > acpJsonRpcDefaultMaxFrameBytes) {
          throw const AcpProtocolException(
            'Too much session activity during setup',
          );
        }
      } finally {
        _loadRecoveryMode = null;
        unawaited(earlySubscription?.cancel());
        if (holdHistoryReplay) _finishHistoryReplayPublication();
      }
      if (_fellBackToFreshSession &&
          existingSessionId != null &&
          resolvedSessionId != existingSessionId) {
        await attachment.capabilityService?.closeSession(existingSessionId);
      }
      _key = AcpSessionKey.of(
        hostId: hostId,
        providerId: providerId,
        bridgeId: bridgeId,
        acpSessionId: resolvedSessionId,
      );
      _setOpenSessionId(resolvedSessionId);
      _syncPermissionPolicies();
      _syncAllowedRoots();
      if (cancelled?.call() == true ||
          (userInitiatedResume &&
              (!await background!.confirm() || _manager._appLocked))) {
        throw _LaunchException(_key, acpBackgroundReconnectCancelled);
      }

      // A brand-new session's id was unknown until session/new returned, so its
      // update subscription is established here. When a missing-session restart
      // fell back to session/new, replay any early updates for the new id and
      // release the setup routing hold before applying remembered config so
      // early notifications cannot overwrite it and follow-up updates arrive.
      if (existingSessionId == null || _fellBackToFreshSession) {
        for (final (event, receivedRequests) in earlyUpdates) {
          if (_ownsSession(event.sessionId)) {
            _onSessionUpdate(event, receivedRequests: receivedRequests);
          }
        }
        if (existingSessionId == null) {
          _subscribeSessionStreams();
        }
        attachment.client.finishSessionRoutingSetup();
        _flushPendingSessionUpdates();
        // Older clients saved Auto-accept edits without setting an agy mode.
        // Explicit launch picks and saved provider modes take precedence.
        final saved = _savedConfigForNewSession;
        final applyEdits =
            requestAntigravityEdits &&
            !_skipSavedPermissionOptions &&
            !_workspace.initialConfigOptions.containsKey('mode') &&
            saved?.configOptions['mode'] == null &&
            saved?.legacyModeId == null;
        await _applySavedSessionConfig(init: init, cancelled: cancelled);
        if (applyEdits && cancelled?.call() != true) {
          await _restoreAntigravityMode();
        }
        await _applyInheritedPermissionPolicy(cancelled: cancelled);
        if (cancelled?.call() == true || _disposed || !_holdsAttachment) {
          throw _LaunchException(_key, acpBackgroundReconnectCancelled);
        }
        // Push the session-scoped handoff configuration now that the session
        // id and any saved/inherited permission options have settled.
        unawaited(_configureHandoff());
      } else if (_permissionPolicy == AcpPermissionPolicy.readOnly &&
          !reattachingActiveTurn &&
          !_detachedTurnInFlight) {
        _applyInheritedPermissions = true;
        await _applyInheritedPermissionPolicy(cancelled: cancelled);
        if (cancelled?.call() == true || _disposed || !_holdsAttachment) {
          throw _LaunchException(_key, acpBackgroundReconnectCancelled);
        }
        unawaited(_configureHandoff());
      } else {
        _applyInheritedPermissions = false;
      }
      // agy keeps mode in the running process, not in its conversation
      // history. Restore only this chat's choice, never a different chat's
      // saved default or a mode on an already running session.
      if (existingSessionId != null &&
          modeToRestore != null &&
          !reattachingActiveTurn &&
          !_detachedTurnInFlight &&
          !_fellBackToFreshSession &&
          cancelled?.call() != true) {
        await _restoreAntigravityMode(restartMode: modeToRestore);
        _checkSetupAuthorization(cancelled);
      }
      if (_awaitingRecoveryMode) {
        _awaitingRecoveryMode = false;
        unawaited(_configureHandoff());
      }
      _setupStatus = null;
      _freshBridge = false;
      _fallbackToFreshSessionOnMissing = false;
      if (reattachingActiveTurn) _activeTurnToken++;
      _update(
        (s) => s.copyWith(
          status:
              s.status == AcpConnectionStatus.connecting ||
                  s.status == AcpConnectionStatus.initializing
              ? AcpConnectionStatus.ready
              : s.status,
          // A prompt from another device may have arrived during setup.
          promptStatus: reattachingActiveTurn || _detachedTurnInFlight
              ? AcpPromptStatus.streaming
              : AcpPromptStatus.idle,
          activeTurnToken: reattachingActiveTurn
              ? _activeTurnToken
              : s.activeTurnToken,
          lastActivityAt: _clock(),
        ),
        key: _key,
      );
    } finally {
      _setupStatus = null;
    }
    _showHeldPromptsAndMonitor(turnRunning: reattachingActiveTurn);
    // SSH recovery may have restored readiness while history was still held,
    // so the readiness transition's earlier drain could not send input.
    scheduleMicrotask(() => unawaited(_drainPromptQueue()));
    return _key;
  }

  // A peer's initial load is setup, not a running prompt. Stay in the
  // initializing state with permission routing enabled until it settles.
  Future<MonkeyMuxAcpBridgeMetadata> _restoredBridgeForSetup(
    String sessionId,
    bool Function()? cancelled,
  ) async {
    final waiting = Stopwatch();
    while (true) {
      _checkSetupAuthorization(cancelled);
      if (_disposed || !_holdsAttachment) {
        throw const AcpConnectionClosedException();
      }
      final current = await attachment.readStatus();
      _checkSetupAuthorization(cancelled);
      if (_disposed ||
          !_holdsAttachment ||
          current.id != _key.bridgeId ||
          current.providerId != _key.providerId ||
          current.state != MonkeyMuxAcpProviderState.running) {
        throw const AcpConnectionClosedException();
      }
      if (!current.recoveryPending || !current.hasTurnInFlightFor(sessionId)) {
        if (!waiting.isRunning || current.sessionId == sessionId) {
          return current;
        }
        break;
      }
      if (waiting.elapsed >= const Duration(seconds: 60)) break;
      waiting.start();
      await Future<void>.delayed(const Duration(milliseconds: 350));
    }
    throw _LaunchException(
      _key,
      const AcpSessionError(
        kind: AcpSessionErrorKind.bridgeUnavailable,
        message: 'The other device did not finish restoring this conversation. Try again.',
        retryable: true,
      ),
    );
  }

  /// Runs session setup, letting [chooseAuthentication] resolve one
  /// authentication-required failure.
  ///
  /// An `agent` method is authenticated on this same connection by the
  /// chooser, then setup is retried exactly once. A `terminal` method is never
  /// sent to `authenticate`: the launch fails carrying the interactive login
  /// so the caller can run it and then start over with a fresh bridge.
  Future<String> _establishSessionWithSignIn(
    String? existingSessionId,
    AcpInitializeResult init,
    AcpAuthenticationChooser? chooseAuthentication, {
    required MonkeyMuxAcpBridgeMetadata? liveBridge,
    required bool mustLoad,
    String? restartMode,
    bool Function()? cancelled,
  }) async {
    // A new attachment's liveness was reset when it was acquired (see
    // _acquireLease), so the bridge's attach
    // snapshot of still-running children survives this setup. Suggestions
    // describe the conversation before the reload; the agent sends fresh ones.
    if (existingSessionId != null && _state.promptSuggestions.isNotEmpty) {
      _update(
        (s) => s.copyWith(promptSuggestions: const <AcpPromptSuggestion>[]),
      );
    }
    try {
      return await _establishSession(
        existingSessionId,
        init,
        liveBridge: liveBridge,
        restartMode: restartMode,
        attaching: !mustLoad,
        mustLoad: mustLoad,
        cancelled: cancelled,
      );
    } on _LaunchException catch (error) {
      final methods = displayableAcpAuthMethods(init.authMethods);
      if (cancelled?.call() == true ||
          chooseAuthentication == null ||
          error.error.kind != AcpSessionErrorKind.authenticationRequired ||
          methods.isEmpty ||
          _disposed) {
        rethrow;
      }
      _diagnostics.info(
        'acp.session',
        'auth_choice_requested',
        fields: {
          'methodCount': methods.length,
          'terminalMethodCount': methods.where((m) => m.isTerminal).length,
          'reconnect': existingSessionId != null,
        },
      );
      final choice = await chooseAuthentication(
        AcpAuthenticationRequest(
          hostId: _key.hostId,
          providerId: _key.providerId,
          providerLabel: _providerLabel,
          methods: methods,
          authenticate: authenticateWithMethod,
          refreshAuthentication: _refreshAuthenticationForChooser,
        ),
      );
      if (_disposed || cancelled?.call() == true) rethrow;
      switch (choice) {
        case AcpAuthenticationCompleted():
          _diagnostics.info('acp.session', 'auth_setup_retry');
          clearAuthenticationRequired(status: AcpConnectionStatus.initializing);
          return _establishSession(
            _freshBridge && _fellBackToFreshSession ? null : existingSessionId,
            init,
            liveBridge: liveBridge,
            restartMode: restartMode,
            mustLoad: mustLoad,
            cancelled: cancelled,
          );
        case AcpAuthenticationInTerminal(:final method):
          final launch = terminalAuthLaunch(method);
          if (launch == null) rethrow;
          _diagnostics.info('acp.session', 'auth_terminal_chosen');
          throw _LaunchException(
            error.key,
            error.error,
            terminalAuthentication: launch,
          );
        case null:
          _diagnostics.info('acp.session', 'auth_choice_declined');
          rethrow;
      }
    }
  }

  AcpInitializeResult? get _knownInitialization =>
      attachment.initialization ?? _state.initialization;

  /// Sends `authenticate` for an advertised `agent` [method] on the live
  /// connection, bounded by [acpAgentAuthenticationTimeout].
  ///
  /// Intercepted remote browser-open URLs (from MonkeyMux's `$BROWSER`/`open`
  /// shims or Grok's `_x.ai/auth/get_url`) are opened on this device with
  /// transparent SSH loopback forwarding for OAuth callbacks.
  ///
  /// Completes with `null` on success or a safe error; never throws.
  Future<AcpSessionError?> authenticateWithMethod(
    AcpAuthMethod method, {
    AcpRequestCancellation? cancellation,
    void Function(AcpAuthBrowserLaunch launch)? onBrowserLaunch,
  }) async {
    final advertised =
        _knownInitialization?.authMethods ?? const <AcpAuthMethod>[];
    if (!method.isAgent ||
        !advertised.any((candidate) => candidate.id == method.id)) {
      // Terminal methods MUST NOT be sent to authenticate, and only advertised
      // method ids are valid.
      return const AcpSessionError(
        kind: AcpSessionErrorKind.unsupportedCapability,
        message: 'This sign-in method cannot be completed by the agent.',
      );
    }
    if (_disposed || !_holdsAttachment) {
      return const AcpSessionError(
        kind: AcpSessionErrorKind.transport,
        message: 'The agent connection closed.',
        retryable: true,
      );
    }
    final elapsed = Stopwatch()..start();
    _diagnostics.info(
      'acp.session',
      'authenticate_start',
      fields: {'hostId': _key.hostId},
    );
    final browserSession = _manager._createAuthBrowserSession(_key.hostId);
    final openedUrls = <String>{};
    var authFinished = false;
    var receivedBrowserUrl = false;

    bool ended() =>
        authFinished || _disposed || cancellation?.isCancelled == true;

    Future<void> handleAuthUrl(Uri uri, {String? userCode}) async {
      final safeUri = parseSafeAcpAuthUri(uri.toString());
      if (safeUri == null || ended()) return;
      final urlKey = safeUri.toString();
      if (!openedUrls.add(urlKey)) return;
      receivedBrowserUrl = true;
      final resolvedCode = _resolveAuthUserCode(
        safeUri,
        explicitCode: userCode,
      );
      final openResult = await browserSession.openUrl(
        safeUri,
        cancelled: ended,
      );
      void emitLaunch(AcpAuthBrowserOpenResult result) {
        if (ended()) return;
        onBrowserLaunch?.call(
          AcpAuthBrowserLaunch(
            uri: safeUri,
            launched: result.launched,
            hasLoopbackTarget: result.hasLoopbackTarget,
            loopbackForwarded: result.loopbackForwarded,
            loopbackBindFailed: result.loopbackBindFailed,
            usedInAppBrowser: result.usedInAppBrowser,
            userCode: resolvedCode,
            reopen: () async {
              final retry = await browserSession.openUrl(
                safeUri,
                cancelled: ended,
              );
              emitLaunch(retry);
              return retry.launched;
            },
          ),
        );
      }

      emitLaunch(openResult);
    }

    final browserUrlSub = attachment.authBrowserUrls.listen((uri) {
      unawaited(
        handleAuthUrl(uri).catchError((Object _) {
          // Opening a browser is best-effort.
        }),
      );
    });

    final shouldPollGrokAuthUrl =
        attachment.supportsPrivateAuthUrlPolling &&
        (_key.providerId == acpGrokBuildProvider.id ||
            method.id == 'grok.com' ||
            (_knownInitialization?.agentCapabilities.meta.keys.any(
                  (key) => key.startsWith('x.ai/'),
                ) ??
                false));
    final pollStop = Completer<void>();
    AcpRequestCancellation? activePollCancel;
    void stopPolling() {
      if (!pollStop.isCompleted) pollStop.complete();
      activePollCancel?.cancel();
    }

    if (shouldPollGrokAuthUrl) {
      unawaited(
        _pollGrokAuthUrl(
          stop: pollStop.future,
          shouldStop: () => ended() || receivedBrowserUrl,
          onActivePollCancel: (cancel) => activePollCancel = cancel,
          onUrl: handleAuthUrl,
        ).catchError((Object _) {
          // Best-effort Grok URL polling never fails authentication.
        }),
      );
    }

    try {
      await attachment.client.authenticate(
        method.id,
        timeout: acpAgentAuthenticationTimeout,
        cancellation: cancellation,
      );
      _diagnostics.info(
        'acp.session',
        'authenticate_complete',
        fields: {'durationMs': elapsed.elapsedMilliseconds},
      );
      unawaited(attachment.authStatus.refresh());
      unawaited(attachment.quota.refresh());
      return null;
    } on Object catch (error) {
      _diagnostics.warning(
        'acp.session',
        'authenticate_failed',
        fields: {
          'durationMs': elapsed.elapsedMilliseconds,
          'errorType': error.runtimeType,
          if (error is AcpRemoteException) 'errorCode': error.code,
        },
      );
      return switch (error) {
        AcpRequestTimeoutException() => const AcpSessionError(
          kind: AcpSessionErrorKind.timeout,
          message: 'Sign-in did not finish in time.',
        ),
        final AcpRemoteException remote => AcpSessionError(
          kind: AcpSessionErrorKind.authenticationRequired,
          message: _safeAcpRemoteError(remote),
        ),
        _ => _mapClientError(error),
      };
    } finally {
      authFinished = true;
      stopPolling();
      await browserUrlSub.cancel();
      await browserSession.close();
    }
  }

  /// Polls Grok's `_x.ai/auth/get_url` extension method during an active
  /// `authenticate` call so device-code and OIDC URLs open on this device even
  /// on macOS/Windows hosts where Grok's native browser crate bypasses
  /// `$BROWSER` and `PATH`.
  Future<void> _pollGrokAuthUrl({
    required Future<void> stop,
    required bool Function() shouldStop,
    required void Function(AcpRequestCancellation? cancel) onActivePollCancel,
    required Future<void> Function(Uri uri, {String? userCode}) onUrl,
  }) async {
    const initialDelay = Duration(milliseconds: 250);
    const pollInterval = Duration(milliseconds: 400);
    const maxAttempts = 40;
    await Future.any<void>([Future<void>.delayed(initialDelay), stop]);
    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      if (shouldStop()) return;
      final pollCancel = AcpRequestCancellation();
      onActivePollCancel(pollCancel);
      try {
        final response = await attachment.client.connection.request(
          '_x.ai/auth/get_url',
          params: const <String, Object?>{},
          timeout: const Duration(seconds: 3),
          cancellation: pollCancel,
        );
        if (shouldStop()) return;
        final map = AcpJson.object(response);
        final rawUrl = map?['auth_url'];
        if (rawUrl is String) {
          final uri = parseSafeAcpAuthUri(rawUrl);
          if (uri != null) {
            final rawCode = map?['short_code'] ?? map?['user_code'];
            await onUrl(uri, userCode: rawCode is String ? rawCode : null);
            return;
          }
        }
      } on AcpRemoteException catch (error) {
        // Method not found (-32601) means this agent version does not expose
        // `_x.ai/auth/get_url`; stop polling immediately.
        if (error.code == -32601) return;
      } on Object {
        if (shouldStop()) return;
      } finally {
        onActivePollCancel(null);
      }
      if (shouldStop()) return;
      await Future.any<void>([Future<void>.delayed(pollInterval), stop]);
    }
  }

  static String? _resolveAuthUserCode(Uri uri, {String? explicitCode}) {
    final candidate = (explicitCode ?? uri.queryParameters['user_code'])
        ?.trim();
    if (candidate == null || candidate.isEmpty || candidate.length > 64) {
      return null;
    }
    for (var i = 0; i < candidate.length; i++) {
      final code = candidate.codeUnitAt(i);
      if (code < 0x20 || code == 0x7f) return null;
    }
    return candidate;
  }

  /// Builds the interactive login for an advertised `terminal` [method], or
  /// `null` when it is not advertised or cannot be run literally.
  ///
  /// The advertised descriptor (not the caller's copy) supplies the arguments
  /// and environment.
  AcpTerminalAuthLaunch? terminalAuthLaunch(AcpAuthMethod method) {
    final advertised = _knownInitialization?.authMethods
        .where((candidate) => candidate.id == method.id && candidate.isTerminal)
        .firstOrNull;
    if (advertised == null ||
        !isUsableAcpAuthMethod(advertised) ||
        _launchArgv.isEmpty) {
      return null;
    }
    return AcpTerminalAuthLaunch.forMethod(
      hostId: _key.hostId,
      providerId: _key.providerId,
      providerLabel: _providerLabel,
      method: advertised,
      launchArgv: _launchArgv,
      workingDirectory: _cwd,
    );
  }

  /// Leaves the authentication-required state after a successful sign-in.
  ///
  /// A live session returns to [status] (ready by default); a session that is
  /// not attached keeps its status and only drops the sign-in error.
  void clearAuthenticationRequired({
    AcpConnectionStatus status = AcpConnectionStatus.ready,
  }) {
    if (_disposed) return;
    _update(
      (s) => s.copyWith(
        status: s.status == AcpConnectionStatus.authenticationRequired
            ? status
            : null,
        pendingAuthentication: false,
        clearError: s.error?.kind.requiresAuthentication ?? false,
      ),
    );
  }

  /// Sends `logout` when the agent advertised `auth.logout`.
  Future<AcpSessionError?> logout() async {
    if (!(_knownInitialization?.agentCapabilities.auth.logout ?? false)) {
      return const AcpSessionError(
        kind: AcpSessionErrorKind.unsupportedCapability,
        message: 'This agent does not support signing out.',
      );
    }
    if (_disposed || !_holdsAttachment) {
      return const AcpSessionError(
        kind: AcpSessionErrorKind.transport,
        message: 'The agent connection closed.',
        retryable: true,
      );
    }
    try {
      await attachment.client.logout();
      _diagnostics.info('acp.session', 'logout_complete');
      unawaited(attachment.authStatus.refresh());
      unawaited(attachment.quota.refresh());
      return null;
    } on Object catch (error) {
      _diagnostics.warning(
        'acp.session',
        'logout_failed',
        fields: {
          'errorType': error.runtimeType,
          if (error is AcpRemoteException) 'errorCode': error.code,
        },
      );
      return _mapClientError(error);
    }
  }

  /// Sends `session/set_title` when the agent advertised
  /// `sessionCapabilities.title`, then shows and saves the stored title.
  Future<AcpSessionError?> rename(String title) async {
    if (!(_knownInitialization?.agentCapabilities.session.title ?? false)) {
      return const AcpSessionError(
        kind: AcpSessionErrorKind.unsupportedCapability,
        message: 'This agent does not support renaming sessions.',
      );
    }
    final requested = title.trim();
    if (requested.isEmpty) {
      return const AcpSessionError(
        kind: AcpSessionErrorKind.unknown,
        message: 'Enter a name for this session.',
      );
    }
    if (_disposed || !_holdsAttachment) {
      return const AcpSessionError(
        kind: AcpSessionErrorKind.transport,
        message: 'The agent connection closed.',
        retryable: true,
      );
    }
    try {
      final stored = await attachment.client.setSessionTitle(
        _key.acpSessionId,
        requested,
      );
      if (_disposed) return null;
      final shown = stored.trim().isEmpty ? requested : stored;
      _update((s) => s.copyWith(title: shown));
      _diagnostics.info('acp.session', 'title_set');
      await _manager._recordRecent(_state);
      return null;
    } on Object catch (error) {
      _diagnostics.warning(
        'acp.session',
        'title_set_failed',
        fields: {
          'errorType': error.runtimeType,
          if (error is AcpRemoteException) 'errorCode': error.code,
        },
      );
      return _mapClientError(error);
    }
  }

  /// The cursor [cursorId] of this session: as the host has it, [paged], with an
  /// earlier part of the conversation, and as the agent announced it here since.
  AcpSessionCursor? sessionCursor(String cursorId, [AcpSessionCursor? paged]) {
    final here = _timelineBuilder.snapshot().cursors[cursorId];
    if (paged?.cursorId != cursorId) return here;
    return here == null ? paged : paged?.continuedBy(here);
  }

  /// Stops offering [cursor] for what the agent refused it for.
  void _withdrawCursor(AcpSessionCursor cursor, {bool canFork = false}) {
    _timelineBuilder.apply(
      AcpCursorUpdate(
        cursorId: cursor.cursorId,
        anchor: cursor.anchor,
        hasCapabilities: true,
        canFork: canFork,
      ),
    );
    _update((s) => s.copyWith(timeline: _timelineBuilder.snapshot()));
  }

  var _rewinding = false;

  /// The cursor of the last `session_rewound` applied since the rewind in
  /// progress was asked for.
  String? _rewoundCursorId;

  /// Sends `session/rewind`. The agent reports what it removed with a
  /// `session_rewound` update before it answers.
  Future<AcpRewindResult> rewind(
    String cursorId, {
    AcpSessionCursor? paged,
  }) async {
    AcpRewindResult refused(AcpSessionError error) =>
        (error: error, mayHaveRemoved: false);
    if (_disposed ||
        !_holdsAttachment ||
        isHeldElsewhere ||
        _state.status != AcpConnectionStatus.ready) {
      return refused(
        const AcpSessionError(
          kind: AcpSessionErrorKind.transport,
          message: 'The agent is not connected.',
          retryable: true,
        ),
      );
    }
    if (_rewinding ||
        _isPromptOpen ||
        _promptQueue.isNotEmpty ||
        _backgroundWork.state.agentTurn) {
      return refused(
        const AcpSessionError(
          kind: AcpSessionErrorKind.unknown,
          message: 'Wait for the agent to finish, then try again.',
          retryable: true,
        ),
      );
    }
    final cursor = sessionCursor(cursorId, paged);
    if (cursor == null || !cursor.canRewind) {
      return refused(AcpSessionManager._staleRewindCursorError);
    }
    // A prompt sent while the agent rewinds would be shown among the messages
    // being removed.
    _rewinding = true;
    _rewoundCursorId = null;
    final held = _manager._holdDispatch([_key]);
    try {
      await attachment.client.rewindSession(
        sessionId: _key.acpSessionId,
        cursorId: cursorId,
        timeout: _rewindTimeout,
      );
      if (!_disposed) _applyReceivedSessionUpdates();
      await _rewoundRestShown();
      _diagnostics.info('acp.session', 'rewound');
      return (error: null, mayHaveRemoved: true);
    } on Object catch (error) {
      if (!_disposed) _applyReceivedSessionUpdates();
      final rewound = _rewoundCursorId == cursorId;
      await _rewoundRestShown();
      _diagnostics.warning(
        'acp.session',
        'rewind_failed',
        fields: {
          'errorType': error.runtimeType,
          if (error is AcpRemoteException) 'errorCode': error.code,
          'rewound': rewound,
        },
      );
      // The history is gone, so for the user this went as asked. If the
      // connection dropped since, the session's status says so.
      if (rewound) return (error: null, mayHaveRemoved: true);
      if (error is! AcpRemoteException) {
        // Without an answer, the agent may still have done it or do it yet.
        return (error: _mapClientError(error), mayHaveRemoved: true);
      }
      if (error.code != -32602) return refused(_mapClientError(error));
      if (!_disposed) {
        _withdrawCursor(
          cursor,
          canFork: sessionCursor(cursorId, paged)?.canFork ?? false,
        );
      }
      return refused(AcpSessionManager._staleRewindCursorError);
    } finally {
      _rewinding = false;
      _manager._releaseDispatch(held);
    }
  }

  /// How long a rewind may take. Agents stop running subagents and wait for
  /// their old process to exit first, for 10 seconds each.
  static const _rewindTimeout = Duration(seconds: 60);

  /// Tells the user which of the [sent] picks the new session did not take,
  /// by comparing them with its setup [result].
  void _noteIgnoredInitialConfigOptions(
    Map<String, Object> sent,
    AcpSessionSetupResult result,
  ) {
    if (sent.isEmpty) return;
    final ignored = acpIgnoredInitialConfigOptions(sent, result.configOptions);
    _diagnostics.info(
      'acp.session',
      'initial_config_options_applied',
      fields: {'sentCount': sent.length, 'ignoredCount': ignored.length},
    );
    final notice = acpIgnoredInitialConfigNotice(ignored, result.configOptions);
    if (notice == null) return;
    _applyWorkspaceNotice([?_workspaceNotice, notice].join(' '));
  }

  /// Re-checks sign-in state via `auth/status` when the agent advertises
  /// `auth.status`, or returns `null` otherwise.
  Future<AcpAuthStatus?> refreshAuthStatus({Duration? waitForChange}) async {
    if (_disposed || !_holdsAttachment) return null;
    if (!attachment.authStatus.supported) return null;
    _diagnostics.info(
      'acp.session',
      'auth_status_refresh_requested',
      fields: {'hostId': _key.hostId},
    );
    final needsRecovery =
        _state.status == AcpConnectionStatus.authenticationRequired ||
        (_state.error?.kind.requiresAuthentication ?? false);
    return attachment.authStatus.refresh(
      waitForChange: waitForChange,
      waitWhenUnchangedSignedIn: needsRecovery,
    );
  }

  /// Refreshes sign-in state from the launch-time auth chooser.
  ///
  /// When the agent advertises `auth.status`, queries it first so the chooser
  /// stays open if the agent still reports unauthenticated. Otherwise returns
  /// `null` so setup retries once directly on the connection.
  Future<AcpSessionError?> _refreshAuthenticationForChooser() async {
    if (_disposed || !_holdsAttachment) {
      return const AcpSessionError(
        kind: AcpSessionErrorKind.transport,
        message: 'The agent connection closed.',
        retryable: true,
      );
    }
    if (!attachment.authStatus.supported) {
      return null;
    }
    final status = await refreshAuthStatus(
      waitForChange: _manager._authStatusRefreshWait,
    );
    if (status?.state == AcpAuthState.unauthenticated) {
      return AcpSessionError(
        kind: AcpSessionErrorKind.authenticationRequired,
        message:
            '$_providerLabel still requires sign-in. Complete sign-in and try '
            'again.',
      );
    }
    return null;
  }

  /// Asks the agent for its account's usage limits, when it can tell.
  Future<void> refreshQuota() async {
    if (_disposed || !_holdsAttachment || isHeldElsewhere) return;
    await attachment.quota.refresh();
  }

  /// Follows the attachment's usage limits, starting from what it knows.
  void _subscribeQuota() {
    unawaited(_quotaSub?.cancel());
    void apply(AcpQuotaSnapshot? quota) {
      if (_disposed || quota == _state.quota) return;
      _update((s) => s.copyWith(quota: quota, clearQuota: quota == null));
    }

    _quotaSub = attachment.quota.changes.listen(apply);
    apply(attachment.quota.current);
  }

  /// Follows the attachment's sign-in state, starting from what it knows.
  void _subscribeAuthStatus() {
    unawaited(_authStatusSub?.cancel());
    final tracker = attachment.authStatus;
    _authStatusSub = tracker.changes.listen(_onAuthStatus);
    final known = tracker.current;
    if (known != null && !identical(known, _state.authStatus)) {
      _update((s) => s.copyWith(authStatus: known));
    }
  }

  void _onAuthStatus(AcpAuthStatus status) {
    if (_disposed) return;
    final previousState = _state.authStatus?.state;
    final tracker = _holdsAttachment ? attachment.authStatus : null;
    final isSignedIn =
        status.state == AcpAuthState.authenticated ||
        status.state == AcpAuthState.notRequired;
    final wasSignedIn =
        previousState == AcpAuthState.authenticated ||
        previousState == AcpAuthState.notRequired;
    final queryWatermark = _authRequiredQuerySequence;
    final updateWatermark = _authRequiredUpdateCount;
    final pushedSinceFailure =
        tracker != null &&
        tracker.lastPublicationWasPush &&
        (updateWatermark == null || tracker.updateCount > updateWatermark);
    final freshQuery =
        tracker == null ||
        queryWatermark == null ||
        tracker.lastPublicationQuerySequence > queryWatermark;
    // Preserve a newer authentication failure until a fresh pushed update or
    // an actual transition into a signed-in state confirms recovery; an
    // unchanged cached `authenticated` query reply or an earlier in-flight
    // query is not sufficient.
    final cleared =
        isSignedIn && (pushedSinceFailure || (!wasSignedIn && freshQuery));
    _update(
      (s) => s.copyWith(
        authStatus: status,
        status:
            cleared &&
                _holdsAttachment &&
                _key.acpSessionId.isNotEmpty &&
                s.status == AcpConnectionStatus.authenticationRequired
            ? AcpConnectionStatus.ready
            : null,
        pendingAuthentication: cleared ? false : null,
        clearError: cleared && (s.error?.kind.requiresAuthentication ?? false),
      ),
    );
  }

  /// After initialize: asks for the sign-in state without delaying session
  /// setup, and warns when a saved model provider was refused.
  void _noteAuthAndModelProviders() {
    unawaited(attachment.authStatus.refresh());
    if (attachment.failedModelProviderCount == 0 || _state.warning != null) {
      return;
    }
    _update(
      (s) => s.copyWith(
        warning: const AcpSessionError(
          kind: AcpSessionErrorKind.unknown,
          message:
              'A saved model provider wasn’t applied, so this chat uses the '
              'agent’s own setting.',
        ),
      ),
    );
  }

  Future<List<AcpProviderInfo>> listModelProviders() => _modelProviderRequest(
    () => attachment.client.listProviders(
      timeout: acpModelProviderRequestTimeout,
    ),
  );

  Future<void> applyModelProvider(AcpModelProviderOverride override) =>
      _modelProviderRequest(
        () => override.disabled
            ? attachment.client.disableProvider(
                override.providerId,
                timeout: acpModelProviderRequestTimeout,
              )
            : attachment.client.setProvider(
                providerId: override.providerId,
                apiType: override.apiType,
                baseUrl: override.baseUrl,
                headers: override.headerMap,
                timeout: acpModelProviderRequestTimeout,
              ),
      );

  /// Runs one `providers/*` request, mapping failures to a safe message.
  Future<T> _modelProviderRequest<T>(Future<T> Function() request) async {
    if (!(_knownInitialization?.agentCapabilities.providers ?? false)) {
      throw const AcpModelProviderException(
        'This agent doesn’t support model providers.',
      );
    }
    if (_disposed || !_holdsAttachment) {
      throw const AcpModelProviderException('The agent connection closed.');
    }
    try {
      return await request();
    } on Object catch (error) {
      _diagnostics.warning(
        'acp.providers',
        'request_failed',
        fields: {
          'errorType': error.runtimeType,
          if (error is AcpRemoteException) 'errorCode': error.code,
        },
      );
      throw AcpModelProviderException(_mapClientError(error).message);
    }
  }

  // Codex reloads MCP servers even when their arguments are unchanged.
  // Until the first turn is persisted this specific refusal leaves the live
  // thread and its existing tools intact. Never infer that from a missing
  // session, a busy thread, or another fork on the same bridge.
  bool _canReuseUnpersistedCodexSession(
    AcpRemoteException error,
    String sessionId,
    MonkeyMuxAcpBridgeMetadata? bridge,
  ) {
    const refusal =
        'Invalid params: Changing mcpServers requires a '
        'persisted session. Create a new session instead';
    if (error.code != -32602 || error.message != refusal) return false;
    return !_freshBridge &&
        _key.providerId == AcpBuiltinProviderIds.codex &&
        bridge != null &&
        bridge.id == _key.bridgeId &&
        bridge.providerId == _key.providerId &&
        bridge.state == MonkeyMuxAcpProviderState.running &&
        bridge.reportsSession(sessionId) &&
        !_hadPromptSubmission &&
        canFallbackToFreshSessionOnMissing;
  }

  void _checkSetupAuthorization(bool Function()? cancelled) {
    if (cancelled?.call() == true) {
      throw _LaunchException(_key, acpBackgroundReconnectCancelled);
    }
  }

  /// Whether the attach alone brought this chat up to date, so that the agent
  /// has nothing to add.
  ///
  /// `session/load` has the agent replay the whole conversation, which for a
  /// long one takes seconds, and even `session/resume` costs a round trip. A
  /// chat this device did not have needs neither when the bridge says it sent
  /// the conversation from its first message, or its end and has the rest. One
  /// that only lost its connection needs neither when the bridge still had all
  /// that it missed and says that the agent has the session open. The bridge
  /// sends the session's current setup along with either.
  ///
  /// Only an [attaching] chat skips the agent altogether. One whose turn just
  /// ended still asks for its setup, but no longer for its history.
  Future<bool> _restoredByAttach(
    String sessionId,
    bool Function()? cancelled, {
    required bool attaching,
  }) async {
    final attached = attachment;
    // The agent has to set up a session it does not run yet, and to be told
    // of a changed workspace.
    if (_freshBridge ||
        _workspaceUnsent ||
        !identical(_openedAttachment, attached)) {
      return false;
    }
    final epoch = _listeningEpoch;
    await attached.waitForReplay();
    _checkSetupAuthorization(cancelled);
    if (epoch != _listeningEpoch) throw const AcpConnectionClosedException();
    // Also when the conversation came whole: the connection can have dropped
    // and come back since, with the session ended in between.
    if (!attached.agentHasOpen(sessionId)) return false;
    final needsHistory =
        _needsInitialHistory ||
        (attached.skippedHistoricalReplay &&
            !identical(_historyLoadedOn, attached));
    if (needsHistory) {
      final hasEarlier = attached.leftEarlierMessages(sessionId);
      if (!_openedBlank ||
          _historyGap ||
          !(hasEarlier || attached.deliveredWholeConversation(sessionId))) {
        return false;
      }
      _needsInitialHistory = false;
      _historyLoadedOn = attached;
      if (hasEarlier) {
        _offerEarlierMessages();
      } else {
        _update((s) => s.copyWith(earlierMessages: AcpEarlierMessages.none));
      }
      _loadedHistoryCleanly = true;
      _clearHistoryUnavailableWarning();
    } else if (_historyGapFillable ||
        attached.client.latestSessionSetupFor(sessionId) == null) {
      return false;
    }
    if (!attaching) return false;
    _setupSkipped = true;
    _diagnostics.info(
      'acp.session',
      'restored_by_attach',
      fields: {'wholeConversation': needsHistory},
    );
    return true;
  }

  /// Whether the setup that just ended asked the agent nothing and found a
  /// turn running. The list this chat was opened from may be older than the
  /// turn, and no answer of the agent told of it.
  bool get _joinedRunningTurn => _setupSkipped && _turnRanAtAttach;

  /// With [mustLoad] the agent has to read the session's conversation back,
  /// whatever the bridge had of it.
  Future<String> _establishSession(
    String? existingSessionId,
    AcpInitializeResult init, {
    MonkeyMuxAcpBridgeMetadata? liveBridge,
    bool attaching = false,
    bool mustLoad = false,
    String? restartMode,
    AcpTimeline? liveBeforeRefresh,
    bool Function()? cancelled,
  }) async {
    _setupSkipped = false;
    _checkSetupAuthorization(cancelled);
    final caps = init.agentCapabilities;
    final workspace = await _workspaceSetup(init);
    _checkSetupAuthorization(cancelled);
    try {
      if (existingSessionId == null) {
        final sessionNew = Stopwatch()..start();
        final picks = _workspace.initialConfigOptions;
        var savedConfig = await _readSavedAgentConfig();
        if (_key.providerId == AcpBuiltinProviderIds.antigravity) {
          // agy exposes one mode over two APIs. Project the same choice into
          // session/new and the fallback pass without changing host defaults.
          final mode =
              restartMode ??
              (_fellBackToFreshSession ? 'default' : null) ??
              savedConfig.configOptions['mode'] ??
              savedConfig.legacyModeId;
          if (mode is String) {
            savedConfig = savedConfig
                .withConfigOption('mode', mode, isPermissionOption: true)
                .withLegacyMode(mode);
          }
        }
        _checkSetupAuthorization(cancelled);
        _savedConfigForNewSession = savedConfig;
        final initialForNew = caps.session.options
            ? mergeAcpInitialConfigOptions(
                saved: savedConfig.configOptions,
                explicit: picks,
                savedPermissionOptionIds: savedConfig.permissionOptionIds,
                explicitModelOptionIds: _workspace.initialConfigModelOptionIds,
                skipSavedPermissions: _skipSavedPermissionOptions,
              )
            : const <String, Object>{};
        final trimmedInstructions = _workspace.instructions?.trim();
        final antigravityExtraMeta =
            !caps.session.systemPrompt &&
                _supportsAntigravitySystemPromptAppend(caps) &&
                trimmedInstructions != null &&
                trimmedInstructions.isNotEmpty
            ? <String, Object?>{
                'antigravity': <String, Object?>{
                  'systemPrompt': <String, Object?>{
                    'append': trimmedInstructions,
                  },
                },
              }
            : const <String, Object?>{};
        final result = await attachment.client.newSession(
          cwd: _cwd,
          mcpServers: workspace.mcpServers,
          instructions: workspace.instructions,
          systemPromptMode: workspace.systemPromptMode,
          additionalDirectories: workspace.additionalDirectories,
          initialConfigOptions: initialForNew,
          extraMeta: antigravityExtraMeta,
        );
        _applySetupResult(result);
        _noteIgnoredInitialConfigOptions(picks, result);
        if (picks.isNotEmpty) {
          await _rememberConfirmedInitialConfigOptions(
            picks,
            result.configOptions,
          );
        }
        _diagnostics.info(
          'acp.session',
          'new_session_complete',
          fields: {'durationMs': sessionNew.elapsedMilliseconds},
        );
        final id = result.sessionId;
        if (id == null || id.isEmpty) {
          throw _LaunchException(
            _key,
            const AcpSessionError(
              kind: AcpSessionErrorKind.protocol,
              message: 'The agent did not return a session id.',
            ),
          );
        }
        _startedEmptyWithoutHistory = true;
        return id;
      }
      if (_unarchiveBeforeEstablish && caps.session.archive) {
        await attachment.client.unarchiveSession(existingSessionId);
        _checkSetupAuthorization(cancelled);
        _unarchiveBeforeEstablish = false;
        attachment.sessionPageCache.forgetSession(existingSessionId);
        _diagnostics.info('acp.session', 'unarchive_before_resume');
      } else if (await _restoredByAttach(
        existingSessionId,
        cancelled,
        attaching: attaching,
      )) {
        return existingSessionId;
      }
      // A newly opened view needs the provider's stored conversation. A live
      // bridge replays provider output, which can omit user prompts, and a
      // successful session/resume can return just the current setup.
      // The transport goes on saying it skipped its replay after this chat got
      // its history.
      final needsHistory =
          _needsInitialHistory ||
          _freshBridge ||
          (attachment.skippedHistoricalReplay &&
              !identical(_historyLoadedOn, attachment));
      if (needsHistory &&
          !mustLoad &&
          caps.loadSession &&
          await _openFromTail(
            existingSessionId,
            workspace,
            cancelled,
            canResume: caps.session.resume,
          )) {
        return existingSessionId;
      }
      if ((needsHistory || _historyGapFillable) && caps.loadSession) {
        final fillsGap = _historyGap;
        final epoch = _listeningEpoch;
        _historyGapTried = true;
        final historyLoad = Stopwatch()..start();
        AcpSessionSetupResult? result;
        try {
          result = await _loadExistingSession(
            existingSessionId,
            workspace,
            cancelled,
            liveBeforeRefresh: liveBeforeRefresh,
          );
        } on AcpRemoteException catch (error) {
          // The conversation is already on screen, only with a gap. An agent
          // that refuses to load it again must not cost the user the session.
          // The gap stays, and the next attachment asks again.
          if (needsHistory) rethrow;
          if (!caps.session.resume) rethrow;
          _diagnostics.info(
            'acp.session',
            'history_gap_load_refused',
            fields: {'errorCode': error.code},
          );
        }
        _checkSetupAuthorization(cancelled);
        if (epoch != _listeningEpoch) {
          throw const AcpConnectionClosedException();
        }
        _needsInitialHistory = false;
        _historyLoadedOn = attachment;
        _workspaceUnsent = false;
        if (result != null) {
          if (result.meta['sessionLoadReady'] != 'replay_idle') {
            _loadedHistoryCleanly = true;
          }
          _clearHistoryUnavailableWarning();
          _applySetupResult(result);
          _diagnostics.info(
            'acp.session',
            'history_load_complete',
            fields: {
              'durationMs': historyLoad.elapsedMilliseconds,
              'freshBridge': _freshBridge,
              'skippedBridgeReplay': attachment.skippedHistoricalReplay,
              'filledGap': fillsGap,
            },
          );
        } else {
          if (caps.session.resume) {
            try {
              final resumed = await attachment.client.resumeSession(
                sessionId: existingSessionId,
                cwd: _cwd,
                mcpServers: workspace.mcpServers,
                instructions: workspace.instructions,
                systemPromptMode: workspace.systemPromptMode,
                additionalDirectories: workspace.additionalDirectories,
              );
              _applySetupResult(resumed);
            } on AcpRemoteException catch (error) {
              // The exact load response proved the live provider already owns
              // this session. A provider-specific resume refusal only prevents
              // optional setup refresh; transport/time-out failures still flow.
              _diagnostics.info(
                'acp.session',
                'already_loaded_resume_rejected',
                fields: {'errorCode': error.code},
              );
            }
          }
        }
        return existingSessionId;
      }
      if (caps.session.resume) {
        final result = await attachment.client.resumeSession(
          sessionId: existingSessionId,
          meta: _recoveryMeta,
          cwd: _cwd,
          mcpServers: workspace.mcpServers,
          instructions: workspace.instructions,
          systemPromptMode: workspace.systemPromptMode,
          additionalDirectories: workspace.additionalDirectories,
        );
        _workspaceUnsent = false;
        _applySetupResult(result);
        return existingSessionId;
      }
      if (caps.loadSession &&
          !(_isLongConversation &&
              !_workspaceUnsent &&
              attachment.agentHasOpen(existingSessionId))) {
        final result = await _loadExistingSession(
          existingSessionId,
          workspace,
          cancelled,
          liveBeforeRefresh: liveBeforeRefresh,
        );
        _checkSetupAuthorization(cancelled);
        _workspaceUnsent = false;
        if (result != null) {
          if (result.meta['sessionLoadReady'] != 'replay_idle') {
            _loadedHistoryCleanly = true;
          }
          _clearHistoryUnavailableWarning();
          _applySetupResult(result);
        }
        return existingSessionId;
      }
      if (_freshBridge) {
        throw const AcpUnsupportedCapabilityException('session/load');
      }
      // Neither resume nor load is advertised. An existing bridge still owns
      // the live provider session, so reconnect can safely retain its id.
      return existingSessionId;
    } on _LaunchException {
      rethrow;
    } on AcpRemoteException catch (error) {
      if (existingSessionId != null &&
          _canReuseUnpersistedCodexSession(
            error,
            existingSessionId,
            liveBridge,
          )) {
        _needsInitialHistory = false;
        _diagnostics.info('acp.session', 'codex_unpersisted_session_reused');
        if (_workspace.mcpServers.isNotEmpty) {
          _applyWorkspaceNotice(
            [
              ?_workspaceNotice,
              'Codex kept the MCP servers this chat started with.',
            ].join(' '),
          );
        }
        return existingSessionId;
      }
      if (existingSessionId != null &&
          _isAcpSessionAlreadyLoadedError(error, existingSessionId)) {
        _diagnostics.info(
          'acp.session',
          'already_loaded_reused',
          fields: {'setupMethod': 'resume'},
        );
        _historyRestoreUnavailable = true;
        return existingSessionId;
      }
      if (_freshBridge &&
          existingSessionId != null &&
          _fallbackToFreshSessionOnMissing &&
          _isAcpSessionNotFoundError(error)) {
        _diagnostics.info(
          'acp.session',
          'restart_missing_session_fallback_new',
          fields: {'errorCode': error.code},
        );
        _fellBackToFreshSession = true;
        _needsInitialHistory = false;
        _historyRestoreUnavailable = false;
        _loadedHistoryCleanly = false;
        attachment.client.holdRoutingForSessionSetup();
        return _establishSession(
          null,
          init,
          restartMode: restartMode,
          cancelled: cancelled,
        );
      }
      if (init.authMethods.isNotEmpty && error.code == -32000) {
        _update(
          (s) => s.copyWith(
            status: AcpConnectionStatus.authenticationRequired,
            pendingAuthentication: true,
            error: const AcpSessionError(
              kind: AcpSessionErrorKind.authenticationRequired,
              message: 'The agent requires authentication.',
            ),
          ),
        );
        throw _LaunchException(
          _key,
          const AcpSessionError(
            kind: AcpSessionErrorKind.authenticationRequired,
            message: 'The agent requires authentication.',
          ),
        );
      }
      throw _LaunchException(
        _key,
        AcpSessionError(
          kind: AcpSessionErrorKind.protocol,
          message: _safeAcpRemoteError(error),
        ),
      );
    } on Object catch (error) {
      throw _LaunchException(_key, _mapClientError(error));
    }
  }

  Future<AcpSessionSetupResult?> _loadExistingSession(
    String sessionId,
    AcpSessionWorkspaceSetup workspace,
    bool Function()? cancelled, {
    required AcpTimeline? liveBeforeRefresh,
  }) async {
    // A load this chat detached from still runs where another chat keeps the
    // connection open. Its replay has to end before the next one starts.
    while (_historyLoadDone != null) {
      await _historyLoadDone;
    }
    _checkSetupAuthorization(cancelled);
    final done = Completer<void>();
    _historyLoadDone = done.future;
    _loadLostConnection = false;
    _loadMissedOutput = false;
    try {
      final result = await _runHistoryLoad(
        sessionId,
        workspace,
        cancelled,
        liveBeforeRefresh: liveBeforeRefresh,
      );
      if (!_loadMissedOutput) _lossyHistoryLoads = 0;
      return result;
    } finally {
      if (_loadMissedOutput) {
        _lossyHistoryLoads++;
        _diagnostics.info(
          'acp.session',
          'history_load_lossy',
          fields: {
            'count': _lossyHistoryLoads,
            'willRetry': _lossyHistoryLoads < _maxLossyHistoryLoads,
          },
        );
      }
      _forgetEarlierMessagesRequest();
      _historyLoadDone = null;
      done.complete();
    }
  }

  /// Offers the messages left on the host again, unless a load brought them.
  void _forgetEarlierMessagesRequest() {
    _wantsEarlierMessages = false;
    if (_state.earlierMessages != AcpEarlierMessages.loading) return;
    _update((s) => s.copyWith(earlierMessages: AcpEarlierMessages.onHost));
  }

  bool get pagesHistory =>
      !_disposed &&
      _holdsAttachment &&
      _state.attached &&
      _key.acpSessionId.isNotEmpty &&
      attachment.pagesHistory;

  Future<String> requestHistory(AcpJsonMap request) =>
      attachment.requestHistory({...request, 'sessionId': _key.acpSessionId});

  /// Gets the pictures that the host sends after the words.
  late final _latePictures = AcpLatePictureLoader(
    request: requestHistory,
    available: () => pagesHistory && attachment.sendsLatePictures,
    settled: ({required forReuse}) =>
        forReuse ? _takeInReplay(null) : attachment.waitForReplay(),
    timeline: () => _timelineBuilder.snapshot(),
    // The copy saved meanwhile lacks them.
    onLoaded: () {
      _savedThrough = null;
      _scheduleSave();
    },
    diagnostics: _diagnostics,
  );

  /// Whether [update] has a picture that comes later.
  static bool _hasLatePicture(AcpSessionUpdate update) => switch (update) {
    AcpContentChunkUpdate(content: AcpImageContent(latePicture: _?)) => true,
    AcpMessageUpdate(:final content) => content.any(_isLate),
    AcpToolCallUpdate(:final content?) => content.any(
      (item) => item is AcpToolContentBlock && _isLate(item.content),
    ),
    AcpToolCallContentChunkUpdate(
      content: AcpToolContentBlock(content: AcpImageContent(latePicture: _?)),
    ) =>
      true,
    _ => false,
  };

  static bool _isLate(AcpContentBlock block) =>
      block is AcpImageContent && block.latePicture != null;

  /// Loads the messages left on the host, once no turn runs.
  bool loadEarlierMessages() {
    if (_disposed ||
        !_holdsAttachment ||
        !_state.attached ||
        _setupStatus != null ||
        !_agentLoadsHistory ||
        _state.earlierMessages != AcpEarlierMessages.onHost) {
      return false;
    }
    _wantsEarlierMessages = true;
    _historyGapTried = false;
    _lossyHistoryLoads = 0;
    _update((s) => s.copyWith(earlierMessages: AcpEarlierMessages.loading));
    _fillHistoryGap();
    return true;
  }

  /// Whether the end of a long conversation, which came with the attach, is
  /// enough to open the chat with.
  ///
  /// `session/resume` has the agent open the session without sending the
  /// conversation again. If the agent refuses, or cannot do that and may not
  /// have the session open, a load has to do both.
  Future<bool> _openFromTail(
    String sessionId,
    AcpSessionWorkspaceSetup workspace,
    bool Function()? cancelled, {
    required bool canResume,
  }) async {
    await _takeInReplay(cancelled);
    if (!_takeLongTail()) {
      _keepCopyOverShortTail();
      return false;
    }
    if (_turnRanAtAttach) {
      // It began after the bridge was looked up.
      _setupSkipped = true;
      _watchesForReplay = true;
      return true;
    }
    final epoch = _listeningEpoch;
    void checkStillOpening() {
      _checkSetupAuthorization(cancelled);
      if (epoch != _listeningEpoch) throw const AcpConnectionClosedException();
    }

    if (canResume) {
      try {
        final setup = await attachment.client.resumeSession(
          sessionId: sessionId,
          cwd: _cwd,
          mcpServers: workspace.mcpServers,
          instructions: workspace.instructions,
          systemPromptMode: workspace.systemPromptMode,
          additionalDirectories: workspace.additionalDirectories,
        );
        checkStillOpening();
        _applySetupResult(setup);
      } on AcpRemoteException catch (error) {
        checkStillOpening();
        if (!_isAcpSessionAlreadyLoadedError(error, sessionId)) {
          _diagnostics.info(
            'acp.session',
            'open_from_tail_refused',
            fields: {'errorCode': error.code},
          );
          return false;
        }
      }
      _workspaceUnsent = false;
    } else if (_workspaceUnsent || !attachment.agentHasOpen(sessionId)) {
      return false;
    }
    return true;
  }

  /// Cancels the load this chat detaches from, which completes [ended],
  /// unless it ends by itself soon.
  ///
  /// Nothing else limits it, and its answer may have been lost. Until the
  /// agent answers, the bridge counts it as a running turn, which a reattach
  /// waits for. It is cancelled once the bridge has sent nothing for a while,
  /// or after a few such waits in any case. That ends its worker too.
  Future<void> _limitAbandonedLoad(Future<void> ended) async {
    final left = attachment;
    final connection = left.client.connection;
    final requestId = connection.loadRequestId(_key.acpSessionId);
    // A load that has not asked the agent yet ends without asking.
    if (requestId == null) return;
    for (var waits = 0; waits < 4; waits++) {
      final delivered = left.lastDeliveredSequence;
      var waiting = false;
      await ended.timeout(
        _manager._abandonedLoadQuietLimit,
        onTimeout: () => waiting = true,
      );
      if (!waiting) return;
      if (left.lastDeliveredSequence == delivered) break;
    }
    if (!connection.cancelRequest(requestId)) return;
    _diagnostics.info('acp.session', 'abandoned_history_load_cancelled');
  }

  /// The response can extend a replayed chunk with no start time. Use the
  /// transcript seen at the hint, before another peer can add a new prompt.
  bool _missingLiveReply(AcpTimeline live, AcpTimelineBuilder replay) {
    Iterable<AcpMessageEntry> messages(AcpTimeline timeline) =>
        timeline.entries.reversed.whereType<AcpMessageEntry>().where(
          (m) => m.parentToolCallId == null && m.role != AcpMessageRole.thought,
        );

    final previous = messages(live);
    final last = previous.firstOrNull;
    if (last == null || last.role != AcpMessageRole.agent) return false;
    if (!identical(messages(_timelineBuilder.snapshot()).firstOrNull, last)) {
      return true;
    }

    final history = messages(replay.snapshot());
    final candidate = last.messageId == null
        ? history.firstOrNull
        : history.firstWhereOrNull(
                (message) =>
                    message.role == last.role &&
                    message.messageId == last.messageId,
              ) ??
              history.firstOrNull;
    if (candidate == null || candidate.role != last.role) return true;
    final identified = candidate.messageId != null && last.messageId != null;
    if (identified && candidate.messageId != last.messageId) return true;

    // Without IDs, two different turns can both say "Done.". Check the
    // prompt as well, if we saw it. Do not splice an ambiguous tail into a
    // replay, which can duplicate rows or associate a reply with another turn.
    if (!identified) {
      AcpMessageEntry? prompt(Iterable<AcpMessageEntry> entries) => entries
          .firstWhereOrNull((entry) => entry.role == AcpMessageRole.user);
      final sent = prompt(previous);
      final echoed = prompt(history);
      if (sent != null &&
          (echoed == null || !_sameMessageContent(sent, echoed))) {
        return true;
      }
    }
    return !_sameMessageContent(last, candidate);
  }

  bool _sameMessageContent(AcpMessageEntry a, AcpMessageEntry b) {
    if (a.content.every((part) => part is AcpTextContent) &&
        b.content.every((part) => part is AcpTextContent)) {
      String textOf(AcpMessageEntry entry) =>
          entry.content.cast<AcpTextContent>().map((part) => part.text).join();
      return textOf(a) == textOf(b);
    }
    return const DeepCollectionEquality().equals(
      a.content.map((block) => block.toJson()).toList(),
      b.content.map((block) => block.toJson()).toList(),
    );
  }

  Future<AcpSessionSetupResult?> _runHistoryLoad(
    String sessionId,
    AcpSessionWorkspaceSetup workspace,
    bool Function()? cancelled, {
    required AcpTimeline? liveBeforeRefresh,
  }) async {
    // session/load replays the whole conversation, including messages already
    // retained locally or delivered by the bridge. Pi's chunks have no message
    // IDs, so appending this replay duplicates old turns at the transcript tail.
    final epoch = _listeningEpoch;
    bool abandoned() => epoch != _listeningEpoch;
    final wasPublicationHeld = _historyReplayPublicationHeld;
    _holdHistoryReplayPublication();
    AcpTimelineBuilder? loadingTimeline;
    AcpHistoryLoad? historyLoad;
    final replayedTail = _loadReplayedTail..clear();
    var historyLost = false;
    // The worker's timeline arrives before any output after the load. A
    // worker that died took the replay with it, and the transport has
    // failed: the load fails too, however the agent answered it.
    Future<void> settleHistoryLoad() async {
      await historyLoad?.finish();
      if (historyLost) {
        throw const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.sshChannel,
          'The history load worker stopped.',
        );
      }
    }

    var loaded = false;
    var replayIdleWon = false;
    Timer? replayIdleTimer;
    try {
      // Cached initialization can finish before the SSH handshake. Its replay
      // must reach the existing timeline before session/load starts a new one.
      await attachment.waitForReplay();
      _checkSetupAuthorization(cancelled);
      if (abandoned()) throw const AcpConnectionClosedException();
      // The attach replayed the transcript's tail, hundreds of updates the
      // pump has not applied yet. A load that brings the conversation
      // replaces the timeline they would go into, so building it first is
      // work thrown away, and done in one go it holds up frames. Their effect
      // on the session's state is applied now, in order; the timeline gets
      // them after the load only if the load leaves it in place. A pending
      // permission needs its tool call from that timeline, so then they are
      // applied as before.
      if (_pendingPermissionRequests.isEmpty) {
        while (_pendingSessionUpdates.isNotEmpty) {
          final notification = _pendingSessionUpdates.removeFirst();
          _sessionUpdatesApplied += 1;
          _applySessionUpdate(notification, toTimeline: false);
          _drainDueBridgeSessionSetups();
          replayedTail.add(notification);
        }
        _drainDueBridgeSessionSetups();
      } else {
        _applyReceivedSessionUpdates();
      }
      final previousTools = {
        for (final entry
            in _timelineBuilder
                .snapshot()
                .entries
                .whereType<AcpToolCallEntry>())
          entry.toolCallId: entry,
      };
      final toolCallDefaults = {
        for (final request in _pendingPermissionRequests)
          acpScopedToolId(
            _childScope(request.sessionId),
            request.permission.toolCall.toolCallId,
          ): previousTools[acpScopedToolId(
                _childScope(request.sessionId),
                request.permission.toolCall.toolCallId,
              )] ??
              AcpToolCallEntry(
                toolCallId: acpScopedToolId(
                  _childScope(request.sessionId),
                  request.permission.toolCall.toolCallId,
                ),
                parentToolCallId: _childScope(request.sessionId) == null
                    ? null
                    : acpChildGroup(request.sessionId),
                order: 0,
              ).merge(request.permission.toolCall),
      };
      final ownTimeline = AcpTimelineBuilder(
        clock: _clock,
        toolCallDefaults: toolCallDefaults,
      );
      loadingTimeline = ownTimeline;
      _loadingTimelineBuilder = ownTimeline;
      _childrenBackInLoad = {};
      _reseedActiveModelFromRemote = true;
      _loadingChildLabels = <String, AcpChildLabel>{};
      _deferredLoadLabelFields =
          <String, ({bool needsTitle, bool needsDescription})>{};
      _checkSetupAuthorization(cancelled);
      final loading = attachment.client.loadSession(
        sessionId: sessionId,
        meta: _recoveryMeta,
        cwd: _cwd,
        mcpServers: workspace.mcpServers,
        instructions: workspace.instructions,
        systemPromptMode: workspace.systemPromptMode,
        additionalDirectories: workspace.additionalDirectories,
        onAnswered: _noteHistoryLoadAnswered,
      );
      // The replay is most of what a load costs, and nothing reads the
      // timeline until it ends: a worker isolate decodes the replay and
      // builds the timeline where the transport supports it. `ownTimeline`
      // then stays empty until the worker's replaces it.
      final connection = attachment.client.connection;
      final loadRequestId = connection.loadRequestId(sessionId);
      if (loadRequestId != null) {
        historyLoad = attachment.beginHistoryLoad?.call(
          sessionId: sessionId,
          loadRequestId: loadRequestId,
          maxFrameBytes: connection.maxFrameSize,
          childParents: Map.of(_childParents),
          toolCallDefaults: toolCallDefaults,
          onChildSession: (parent, child) {
            if (_disposed || !_ownsSession(parent)) return false;
            final known = _childParents.containsKey(child);
            // Taking a child shows its pending requests, and a permission
            // writes its tool call to the timeline at this point of the
            // history: the rest of the load is then applied here.
            if (!known &&
                (attachment.capabilityService?.registry.requests.any(
                      (request) => request.sessionId == child,
                    ) ??
                    false)) {
              return null;
            }
            if (!_admitChild(child, announcedBy: parent)) return false;
            if (!known) _syncAllowedRoots();
            return true;
          },
          onTimeline: (timeline, absorbedCount) {
            final late = _historyLoadLateWrites;
            _historyLoadLateWrites = null;
            if (timeline == null) {
              // The worker died with the replay it had read, and the
              // transport has failed. Keep the conversation as it was.
              historyLost = true;
              return;
            }
            if (!identical(_loadingTimelineBuilder, ownTimeline)) return;
            timeline.rebindClock(_clock);
            for (final write in late ?? const <_TimelineWrite>[]) {
              write(timeline);
            }
            loadingTimeline = timeline;
            _loadingTimelineBuilder = timeline;
            if (_rewoundChildren.isNotEmpty) {
              // Not announced here, and what they send next is live.
              _childrenBackInLoad?.addAll(
                _childrenInTimeline(timeline).intersection(_rewoundChildren),
              );
            }
            if (absorbedCount > 0) _rootOutputRevision++;
          },
        );
        if (historyLoad != null) _historyLoadLateWrites = [];
      }
      final replayIdleGap = !attachment.client.isV2 && historyLoad == null
          ? _manager._sessionLoadReplayIdleGap
          : null;
      final AcpSessionSetupResult result;
      if (replayIdleGap != null) {
        final loadRace = Completer<AcpSessionSetupResult>();
        void completeWithReplayIdle() {
          if (loadRace.isCompleted) return;
          replayIdleWon = true;
          _noteHistoryLoadAnswered();
          final initModeMeta = AcpJson.objectField(
            _knownInitialization?.meta ?? const <String, Object?>{},
            'modeState',
          );
          final fallbackModes =
              _state.modeState ??
              (initModeMeta == null
                  ? null
                  : AcpSessionModeState.fromJson(initModeMeta));
          loadRace.complete(
            AcpSessionSetupResult(
              sessionId: sessionId,
              modes: fallbackModes,
              models: _state.modelState,
              configOptions: _state.configOptions,
              availableCommands: _state.availableCommands.isEmpty
                  ? null
                  : _state.availableCommands,
              meta: const <String, Object?>{'sessionLoadReady': 'replay_idle'},
            ),
          );
        }

        _onLoadReplayActivity = (notification) {
          if (loadRace.isCompleted) return;
          if (!_isQualifyingLoadReplayNotification(notification)) return;
          replayIdleTimer?.cancel();
          replayIdleTimer = Timer(replayIdleGap, completeWithReplayIdle);
        };

        final loadAttachment = attachment;
        final setupEpochBeforeWait = _sessionSetupChangeCount;
        unawaited(
          loading.then(
            (rpcResult) {
              replayIdleTimer?.cancel();
              if (!loadRace.isCompleted) {
                loadRace.complete(rpcResult);
              } else if (replayIdleWon &&
                  !_disposed &&
                  identical(attachment, loadAttachment) &&
                  _key.acpSessionId == sessionId) {
                if (_sessionSetupChangeCount == setupEpochBeforeWait) {
                  _applySetupResult(rpcResult);
                }
                unawaited(_drainPromptQueue());
              }
            },
            onError: (Object error, StackTrace stackTrace) {
              replayIdleTimer?.cancel();
              if (!loadRace.isCompleted) {
                loadRace.completeError(error, stackTrace);
              } else if (replayIdleWon &&
                  !_disposed &&
                  identical(attachment, loadAttachment) &&
                  _key.acpSessionId == sessionId) {
                unawaited(_drainPromptQueue());
              }
            },
          ),
        );
        result = await loadRace.future;
      } else {
        result = await loading;
      }
      if (!replayIdleWon) {
        await settleHistoryLoad();
      }
      loaded = true;
      return result;
    } on AcpRemoteException catch (error) {
      // Its cancelled request says nothing about the session.
      if (abandoned()) throw const AcpConnectionClosedException();
      if (!_isAcpSessionAlreadyLoadedError(error, sessionId)) rethrow;
      await settleHistoryLoad();
      _diagnostics.info(
        'acp.session',
        'already_loaded_reused',
        fields: {'setupMethod': 'load'},
      );
      _historyRestoreUnavailable = true;
      return null;
    } finally {
      replayIdleTimer?.cancel();
      _onLoadReplayActivity = null;
      // A load that failed still takes the worker's unread output back.
      if (historyLoad != null && !replayIdleWon) await historyLoad.finish();
      _historyLoadLateWrites = null;
      await _drainHistoryReplayNotifications();
      // Local answers during setup do not mean the provider replayed the
      // conversation. Restore the bridge tail before choosing a timeline.
      final replayed = loadingTimeline;
      final hasHistory = replayed?.hasReplayedHistory ?? false;
      // The loader and its notification pump can outlive the originating
      // handoff. Always release their buffers, but leave the prior transcript
      // intact when the handoff no longer owns this load.
      final revoked = abandoned() || cancelled?.call() == true;
      // Some agents acknowledge a turn before persisting its final message.
      // Guard only a refresh brought forward by a completion hint. The
      // regular poll and an explicit history load can still fill gaps.
      final behind =
          !revoked &&
          loaded &&
          hasHistory &&
          liveBeforeRefresh != null &&
          _missingLiveReply(liveBeforeRefresh, replayed!);
      if (behind) {
        _state = _state.copyWith(earlierMessages: AcpEarlierMessages.onHost);
      }
      if ((!loaded || historyLost || revoked) &&
          (historyLost || hasHistory || (revoked && replayedTail.isNotEmpty))) {
        // Output that arrived during the load goes with it, and counts as
        // delivered.
        _historyGap = true;
      }
      if (!revoked && (!loaded || historyLost || !hasHistory || behind)) {
        // The load did not bring the conversation: keep what the bridge
        // replayed.
        _applyLoadReplayedTail();
      }
      if (!revoked &&
          loaded &&
          !historyLost &&
          !behind &&
          replayed != null &&
          (hasHistory || _timelineBuilder.isEmpty)) {
        // Output missing from a connection opened before the load asked for
        // the history is part of that history.
        if (!_loadMissedOutput) _historyGap = false;
        _repeatsHistory = false;
        _watchesForReplay = false;
        final loadedLabels = <String, AcpChildLabel>{
          ...replayed.childLabels,
          ...?_loadingChildLabels,
        };
        final deferred = _deferredLoadLabelFields;
        Map<String, AcpChildActivity>? hydratedStates;
        for (final entry in loadedLabels.entries) {
          final pending = deferred?[entry.key];
          final live = _state.childStates[entry.key];
          if (live == null) {
            _rememberChildLabel(entry.key, entry.value);
          } else if (pending != null &&
              (pending.needsTitle || pending.needsDescription)) {
            final title = pending.needsTitle ? entry.value.title : live.title;
            final description = pending.needsDescription
                ? entry.value.description
                : live.description;
            _rememberChildLabel(entry.key, (
              title: title,
              description: description,
            ));
            if (title != live.title || description != live.description) {
              (hydratedStates ??= Map.of(_state.childStates))[entry.key] = (
                title: title,
                description: description,
                status: live.status,
                canCancel: live.canCancel,
                stopping: live.stopping,
              );
            }
          }
        }
        if (hydratedStates != null) {
          _state = _state.copyWith(childStates: hydratedStates);
        }
        // Replayed history replaces the timeline builder and resets entry
        // orders, so any previous in-memory reset boundary is no longer
        // comparable.
        if (_state.handoffContextResetAfterOrder != null) {
          _state = _state.copyWith(clearHandoffContextResetAfterOrder: true);
        }
        _remoteToLocalUserMessageIds.clear();
        if (hasHistory) {
          // One that lost a part of a long conversation is not repeated
          // unless the user asks again.
          final incomplete =
              _loadMissedOutput &&
              (_isLongConversation ||
                  approximateTimelineBytes(replayed.snapshot()) >=
                      _longConversationBytes);
          _state = _state.copyWith(
            earlierMessages: incomplete
                ? AcpEarlierMessages.onHost
                : AcpEarlierMessages.none,
          );
          if (!_loadMissedOutput) _clearReplayOverflowWarning();
        }
        _timelineBuilder = replayed
          ..retainPendingToolCalls({
            for (final request in _pendingPermissionRequests)
              acpScopedToolId(
                _childScope(request.sessionId),
                request.permission.toolCall.toolCallId,
              ),
          })
          // Local prompts continue to use the original builder while loading,
          // so input queued during the replay also keeps its ID and dispatches.
          ..retainPendingPromptsFrom(
            _timelineBuilder,
            pendingMessageIds: {
              for (final prompt in _promptQueue) prompt.localMessageId,
            },
          );
        if (_rewoundChildren.isNotEmpty) {
          _rewoundChildren.removeAll(_childrenBackInLoad ?? const {});
        }
        _childrenBackInLoad = null;
      } else if (!revoked && replayed != null) {
        // Only the local answers survive a discarded replay. An adopted
        // replay already has them in order among the provider's messages.
        _timelineBuilder.retainQuestionResponsesFrom(replayed);
      }
      replayedTail.clear();
      _loadingTimelineBuilder = null;
      _discardChildrenBackInLoad();
      _loadingChildLabels = null;
      _deferredLoadLabelFields = null;
      // An abandoned load let go of the publication when it was abandoned.
      if (!wasPublicationHeld && !abandoned()) {
        _finishHistoryReplayPublication();
        _update(
          (state) => state.copyWith(timeline: _timelineBuilder.snapshot()),
        );
        _showHeldRemotePrompts();
        if (_turnEndHinted) _onTurnEndHint();
      }
    }
  }

  void _clearHistoryUnavailableWarning() {
    if (_state.warning?.kind == AcpSessionErrorKind.historyUnavailable) {
      _update((state) => state.copyWith(clearWarning: true));
    }
  }

  /// Takes the subagents that a discarded load listed for removed again.
  /// What they sent since its answer was taken for live state.
  void _discardChildrenBackInLoad() {
    final back = _childrenBackInLoad;
    _childrenBackInLoad = null;
    if (back == null || back.isEmpty) return;
    final gone = _withDescendants(back);
    _rememberRewoundChildren(gone);
    _state = _withoutChildren(_state, gone);
  }

  /// The loaded conversation holds what the bridge no longer had.
  void _clearReplayOverflowWarning() {
    if (_state.warning?.kind == AcpSessionErrorKind.replayOverflow) {
      _update((state) => state.copyWith(clearWarning: true));
    }
  }

  Iterable<cap.AcpPendingPermission> get _pendingPermissionRequests =>
      (attachment.capabilityService?.registry.requests ??
              const <cap.AcpPendingClientRequest>[])
          .whereType<cap.AcpPendingPermission>()
          .where((request) => _ownsSession(request.sessionId));

  void _applyHistoryUnavailableWarningIfNeeded() {
    if (!_historyRestoreUnavailable ||
        _timelineBuilder.snapshot().entries.isNotEmpty) {
      return;
    }
    _update(
      (state) => state.copyWith(
        warning: const AcpSessionError(
          kind: AcpSessionErrorKind.historyUnavailable,
          message: 'Earlier messages could not be restored in this view.',
        ),
      ),
    );
  }

  void _applySetupResult(AcpSessionSetupResult result, {bool live = false}) {
    final previousMode = live ? _currentAntigravityMode : null;
    final previousModePolicy = inferAcpModePermissionPolicy(
      _state.configOptions,
      _state.modeState,
      providerId: _key.providerId,
    );
    // The bridge passes on what the agent answered a change with, to every
    // device. For a choice the agent applies when the turn ends that is the
    // old value, and it does not undo the choice shown as waiting.
    final configOptions =
        result.hasConfigOptions || result.configOptions.isNotEmpty
        ? _configOptionsToShow(
            _bounded(result.configOptions, _maxSessionListEntries),
          )
        : null;
    _update(
      (s) => s.copyWith(
        modeState: result.modes,
        modelState: withoutUnavailableCopilotFusionModel(
          _key.providerId,
          result.models,
        ),
        configOptions: configOptions ?? s.configOptions,
        deferredConfigOptionIds: configOptions == null
            ? null
            : _deferredConfigValues.keys.toSet(),
        availableCommands: result.availableCommands == null
            ? s.availableCommands
            : _bounded(result.availableCommands!, _maxSessionListEntries),
      ),
      fromRemoteBaseline: true,
    );
    // A peer's set_mode reply may only reach us as a refreshed setup.
    // An initial snapshot, a cached setup or a replay is never a live choice.
    final changedMode =
        live &&
        _currentAntigravityMode != null &&
        _currentAntigravityMode != previousMode;
    if (changedMode) _currentModeUpdateCount++;
    _reconcileProviderPermissionPolicy(
      configOptions: _state.configOptions,
      modeState: _state.modeState,
      previousModePolicy: previousModePolicy,
      isExplicitOrLiveChange: changedMode,
    );
    if (changedMode) _confirmAntigravityRestriction();
  }

  /// Reconciles local [_permissionPolicy] with the provider's active
  /// permission selector or permission-bearing mode so subagents and handoffs
  /// inherit changes made through provider-side permission controls.
  void _reconcileProviderPermissionPolicy({
    required List<AcpSessionConfigOption> configOptions,
    required AcpSessionModeState? modeState,
    required AcpPermissionPolicy? previousModePolicy,
    required bool isExplicitOrLiveChange,
    bool fromUserAction = false,
  }) {
    if (_applyInheritedPermissions) return;
    if (_permissionPolicy == AcpPermissionPolicy.readOnly && !fromUserAction) {
      if (!_enforcingReadOnlyControls &&
          _holdsAttachment &&
          !_disposed &&
          _key.acpSessionId.isNotEmpty &&
          _hasUnreconciledReadOnlyControls()) {
        unawaited(_enforceReadOnlyProviderControls());
      }
      return;
    }
    AcpPermissionPolicy? target;
    final dedicated = inferAcpDedicatedPermissionPolicy(configOptions);
    final modePolicy = inferAcpModePermissionPolicy(
      configOptions,
      modeState,
      providerId: _key.providerId,
    );
    if (dedicated != null) {
      target = modePolicy != null && modePolicy.index > dedicated.index
          ? modePolicy
          : dedicated;
    } else if (modePolicy != null) {
      if (modePolicy.index > _permissionPolicy.index) {
        target = modePolicy;
      } else if (isExplicitOrLiveChange &&
          previousModePolicy != null &&
          previousModePolicy.index > AcpPermissionPolicy.ask.index &&
          modePolicy.index < previousModePolicy.index) {
        target = modePolicy;
      }
    }
    if (target == null || target == _permissionPolicy) return;
    _permissionPolicy = target;
    _syncPermissionPolicies();
    if (_savedConfigForNewSession == null) {
      unawaited(_configureHandoff());
    }
    _update((s) => s.copyWith(permissionPolicy: target));
  }

  static bool _isQualifyingLoadReplayNotification(
    AcpSessionNotification notification,
  ) {
    if (notification.isReplay ||
        notification.meta['isReplay'] == true ||
        notification.update.meta['isReplay'] == true) {
      return true;
    }
    return switch (notification.update) {
      AcpContentChunkUpdate(:final content) =>
        content is! AcpTextContent || content.text.isNotEmpty,
      AcpMessageUpdate() ||
      AcpToolCallUpdate() ||
      AcpToolCallContentChunkUpdate() ||
      AcpPlanUpdate() ||
      AcpActivityUpdate() ||
      AcpAvailableCommandsUpdate() ||
      AcpCurrentModeUpdate() ||
      AcpCurrentModelUpdate() ||
      AcpConfigOptionsUpdate() ||
      AcpSessionInfoUpdate() ||
      AcpUsageUpdate() => true,
      _ => false,
    };
  }

  void _subscribeTransport() {
    _transportSub = attachment.transportStates.listen(_onTransportState);
    _transportErrorSub = attachment.transportErrors.listen(_onTransportError);
    _subscribeAuthStatus();
    _subscribeQuota();
    if (attachment.isTransportConnected) {
      _queueTransportConnected = true;
      _hadTransportConnect = true;
    }
    // Seed from a shared attachment that already entered reconnect backoff
    // before this controller subscribed, so setup completion does not promote
    // a disconnected session to ready.
    final latest = attachment.latestTransportState;
    if (latest != null &&
        latest.status == MonkeyMuxAcpTransportStatus.reconnecting) {
      _onTransportState(latest);
    }
  }

  void _subscribeSessionStreams() {
    _subscribeSessionNotifications();
    _subscribeCapabilityRequests();
  }

  void _subscribeSessionNotifications() {
    _updatesSub?.cancel();
    _extensionNotificationsSub?.cancel();
    _mcpUiToolEventsSub?.cancel();
    final client = attachment.client;
    _updatesSub = _listenToBridge(
      attachment.notifications.where(
        (notification) => _ownsSession(notification.sessionId),
      ),
      _onSessionUpdate,
    );
    _extensionNotificationsSub = _listenToBridge(
      client.extensionNotifications,
      _onExtensionNotification,
    );
    _mcpUiToolEventsSub = _listenToBridge(
      attachment.mcpUiToolEvents,
      _onMcpUiToolEvent,
    );
    _hostPromptsSub?.cancel();
    _hostPromptsSub = _listenToBridge(client.hostPrompts, _onHostPrompt);
    _peerPromptsSub?.cancel();
    _peerPromptsSub = _listenToBridge(client.peerPrompts, _onPeerPrompt);
    _peerPromptWithdrawalsSub?.cancel();
    _peerPromptWithdrawalsSub = _listenToBridge(
      client.peerPromptWithdrawals,
      _onPeerPromptWithdrawn,
    );
    _sharedQueuesSub?.cancel();
    _sharedQueuesSub = _listenToBridge(client.sharedQueues, _onSharedQueue);
    _queueRepliesSub?.cancel();
    _queueRepliesSub = _listenToBridge(client.queueReplies, _onQueueReply);
    _queueDoneSub?.cancel();
    _queueDoneSub = _listenToBridge(client.queueDone, _onQueueDone);
    _turnEndHinted = false;
    _answeredRequests.clear();
    _unclaimedResponsesSub?.cancel();
    _unclaimedResponsesSub = _listenToBridge(
      client.connection.unclaimedResponses,
      _onUnclaimedResponse,
    );
    _adoptSharedQueue();
    _backgroundWorkChangesSub?.cancel();
    _backgroundWorkChangesSub = _listenToBridge(
      attachment.backgroundWorkChanges,
      (_) => _syncBackgroundWork(),
    );
    _syncBackgroundWork();
    _sessionSetupsSub?.cancel();
    _sessionSetupsSub = _listenToBridge(
      client.sessionSetups,
      _onBridgeSessionSetup,
    );
    if (_key.acpSessionId.isNotEmpty) {
      final cachedSetup = attachment.client.latestSessionSetupFor(
        _key.acpSessionId,
      );
      if (cachedSetup != null) _onBridgeSessionSetup(cachedSetup, cached: true);
    }
  }

  void _onBridgeSessionSetup(
    AcpSessionSetupResult result, {
    bool cached = false,
  }) {
    if (_disposed ||
        _key.acpSessionId.isEmpty ||
        result.sessionId != _key.acpSessionId ||
        (result.isReplay &&
            _key.providerId == AcpBuiltinProviderIds.antigravity)) {
      return;
    }
    final live =
        _key.providerId == AcpBuiltinProviderIds.antigravity &&
        !cached &&
        _setupStatus == null &&
        !_isActivelyLoadingSession;
    if (_pendingSessionUpdates.isNotEmpty ||
        _pendingBridgeSessionSetups.isNotEmpty) {
      _pendingBridgeSessionSetups.addLast((
        live: live,
        afterEnqueued: _sessionUpdatesEnqueued,
        setup: result,
      ));
      _scheduleSessionUpdatePump();
      return;
    }
    _applySetupResult(result, live: live);
  }

  void _drainDueBridgeSessionSetups() {
    while (!_disposed &&
        _pendingBridgeSessionSetups.isNotEmpty &&
        _pendingBridgeSessionSetups.first.afterEnqueued <=
            _sessionUpdatesApplied) {
      final pending = _pendingBridgeSessionSetups.removeFirst();
      _applySetupResult(pending.setup, live: pending.live);
    }
  }

  AcpBackgroundWork _effectiveBackgroundWork() => attachment.backgroundWorkFor(
    ownsSession: _ownsSession,
    scopeFor: _childScope,
    agentTurn: _backgroundWork.state.agentTurn,
  );

  void _syncBackgroundWork() {
    if (_disposed ||
        !_state.attached ||
        _state.status != AcpConnectionStatus.ready) {
      return;
    }
    final next = _effectiveBackgroundWork();
    if (next != _state.backgroundWork) {
      _update((s) => s.copyWith(backgroundWork: next));
    }
  }

  void _onExtensionNotification(AcpExtensionNotification notification) {
    if (_disposed) return;
    if (notification.method == kAcpCopilotSessionEventMethod) {
      final bridge = _ensureCopilotBridge();
      if (bridge == null) return;
      final result = bridge.handleExtensionNotification(
        notification,
        rootSessionId: _key.acpSessionId,
        idle:
            !_isPromptOpen &&
            !_backgroundWork.state.agentTurn &&
            !_isActivelyLoadingSession,
      );
      for (final endedChildId in result.endedChildSessionIds) {
        attachment.capabilityService?.clearTrackedToolCalls(endedChildId);
      }
      for (final synthesized in result.synthesizedUpdates) {
        if (_ownsSession(synthesized.sessionId)) {
          _onSessionUpdate(synthesized);
        }
      }
      if (result.foregroundSessionId != _key.acpSessionId ||
          _isActivelyLoadingSession) {
        return;
      }
      if (result.foregroundSignal != null) {
        final hadTurn = _backgroundWork.state.agentTurn;
        if (_backgroundWork.observeForegroundSignal(
          running:
              result.foregroundSignal == AcpCopilotForegroundSignal.running,
          promptOpen: _isPromptOpen,
        )) {
          if (hadTurn != _backgroundWork.state.agentTurn) {
            _unpromptedTurnGeneration++;
          }
          // A new foreground run has no prompt dispatch to seed its model.
          // Follow-up model calls within that run keep the current pick.
          final started = !hadTurn && _backgroundWork.state.agentTurn;
          if (started) _applyReceivedSessionUpdates();
          final turn = started ? _beginTurnModel(recordChange: false) : null;
          _update(
            (s) => s.copyWith(
              backgroundWork: _effectiveBackgroundWork(),
              activeModel: turn?.activeModel,
            ),
          );
        }
      }
      if (result.fusionModelId case final modelId?) {
        _onCopilotFusionModel(modelId);
      }
      return;
    }
    if (notification.method == '_session/retrying') {
      _onSessionRetryingNotification(notification);
    }
  }

  void _onCopilotFusionModel(String modelId) {
    if (!_isPromptOpen && !_backgroundWork.state.agentTurn) return;
    _applyReceivedSessionUpdates();
    final active = _state.activeModel;
    // Fusion can publish the same pick in both resolution events and again
    // at phase start. _beginTurnModel clears the pick on the next prompt.
    if (active == null ||
        active.id != kAcpCopilotFusionModelId ||
        modelId == active.id ||
        active.routedModel?.id == modelId) {
      return;
    }
    final model = resolveAcpSessionModel(
      providerId: _key.providerId,
      configOptions: _state.configOptions,
      modelState: _state.modelState,
      overrideModelId: modelId,
    );
    final label = model?.label ?? modelId;
    final order = _timelineBuilder.appendModelChange(
      previousModelLabel: kAcpCopilotFusionLabel,
      previousModelId: active.id,
      modelLabel: label,
      modelId: modelId,
    );
    final routed = AcpActiveModel(
      id: active.id,
      label: active.label,
      routedModel: (id: modelId, label: label),
    );
    if (_isPromptOpen) {
      _currentModelChange
        ?..recordMarker(order)
        ..activeModel = routed;
    }
    _update(
      (s) => s.copyWith(
        activeModel: routed,
        timeline: _timelineBuilder.snapshot(),
      ),
    );
  }

  void _onSessionRetryingNotification(AcpExtensionNotification notification) {
    if (notification.isReplay || _isActivelyLoadingSession) return;
    final params = AcpJson.object(notification.params);
    if (params == null) return;
    final sessionId = AcpJson.identifier(params, 'sessionId');
    if (sessionId == null || !_ownsSession(sessionId)) return;
    final rawCategory = AcpJson.string(params, 'category');
    final category = switch (rawCategory) {
      'rate_limited' => 'rate_limited',
      'timed_out' => 'timed_out',
      'connection' => 'connection',
      'server_error' => 'server_error',
      _ => 'unknown',
    };
    final rawDetail = AcpJson.string(params, 'detail');
    final compactDetail = rawDetail == null
        ? ''
        : _compactAcpErrorText(rawDetail);
    final boundedDetail = compactDetail.isEmpty
        ? null
        : compactDetail.length <= 240
        ? compactDetail
        : '${utf16Prefix(compactDetail, 239)}…';
    final title = switch (category) {
      'rate_limited' => 'Rate limited — retrying',
      'timed_out' => 'Request timed out — retrying',
      'connection' => 'Connection interrupted — retrying',
      'server_error' => 'Agent service error — retrying',
      _ => 'Agent retrying request',
    };
    _diagnostics.info(
      'acp.session',
      'agent_retrying',
      fields: {'category': category},
    );
    final notice = AcpNoticeUpdate.fromJson(<String, Object?>{
      'sessionUpdate': 'notice',
      'severity': 'warning',
      'title': title,
      'description': ?boundedDetail,
    });
    _applyReceivedSessionUpdates();
    final previousRetry = _activeRetryNotice;
    _activeRetryNotice = notice;
    _update(
      (s) => s.copyWith(
        notices: _enqueueNotice(s.notices, notice, replacing: previousRetry),
        lastActivityAt: _clock(),
      ),
    );
  }

  void _onMcpUiToolEvent(McpUiToolEvent event) {
    if (_disposed || !_manager._shouldHandleMcpUiEvent(this, event)) return;
    _applyReceivedSessionUpdates();
    _historyLoadLateWrites?.add(
      (timeline) => timeline.applyMcpUiToolEvent(event, createSnapshot: false),
    );
    (_loadingTimelineBuilder ?? _timelineBuilder).applyMcpUiToolEvent(
      event,
      createSnapshot: false,
    );
    _diagnostics.debug(
      'acp.mcp_ui',
      'tool_event',
      fields: {
        'phase': event.phase.wireValue,
        'hasResourceUri': event.resourceUri != null,
        'hasResult': event.result != null,
      },
    );
    _update(
      (s) => s.copyWith(
        lastActivityAt: _clock(),
        timeline: _timelineBuilder.snapshot(),
      ),
    );
  }

  Future<McpUiResourcePayload> readMcpUiResource({
    required String serverId,
    required String uri,
    Duration? timeout,
  }) async {
    _requireAttachedForMcpUi(requireWriter: false);
    final payload = await attachment.client.readMcpUiResource(
      serverId: serverId,
      uri: uri,
      timeout: timeout,
    );
    _diagnostics.debug(
      'acp.mcp_ui',
      'resource_read',
      fields: {
        'kind': payload.kind.name,
        'legacy': payload.isLegacyUiResource,
        'byteLength': payload.approximateBytes,
      },
    );
    return payload;
  }

  Future<AcpJsonMap> readMcpUiResourceRaw({
    required String serverId,
    required String uri,
    Duration? timeout,
  }) {
    _requireAttachedForMcpUi(requireWriter: false);
    return attachment.client.readMcpUiResourceRaw(
      serverId: serverId,
      uri: uri,
      timeout: timeout,
    );
  }

  Future<Map<String, Object?>> callMcpUiTool({
    required String serverId,
    required String name,
    Map<String, Object?>? arguments,
    Duration? timeout,
  }) async {
    _requireAttachedForMcpUi(requireWriter: true);
    final result = await attachment.client.callMcpUiTool(
      serverId: serverId,
      name: name,
      arguments: arguments,
      timeout: timeout,
    );
    _diagnostics.debug(
      'acp.mcp_ui',
      'tool_called',
      fields: {'isError': result['isError'] == true},
    );
    return result;
  }

  void _requireAttachedForMcpUi({required bool requireWriter}) {
    if (_disposed || !_holdsAttachment || !_state.attached) {
      throw StateError('ACP session is not attached');
    }
    if (requireWriter && isHeldElsewhere) {
      throw const AcpInputHeldElsewhereException(
        delivery: AcpInputDelivery.notSent,
      );
    }
  }

  List<McpUiModelContext> get mcpUiModelContexts =>
      List<McpUiModelContext>.unmodifiable(_mcpUiModelContexts.values);

  void updateMcpUiModelContext(
    String appId,
    List<AcpContentBlock> blocks, {
    String? title,
  }) {
    if (_disposed) return;
    final trimmedId = appId.trim();
    if (trimmedId.isEmpty) return;
    if (blocks.isEmpty) {
      clearMcpUiModelContext(trimmedId);
      return;
    }
    final boundedBlocks = <AcpContentBlock>[];
    var totalBytes = 0;
    for (final block in blocks) {
      if (boundedBlocks.length >= kMcpUiMaxModelContextBlocks) break;
      final bytes = approximateContentBlockBytes(block);
      if (totalBytes + bytes > kMcpUiMaxModelContextBytes) break;
      totalBytes += bytes;
      boundedBlocks.add(block);
    }
    if (boundedBlocks.isEmpty) {
      clearMcpUiModelContext(trimmedId);
      return;
    }
    _mcpUiModelContexts.remove(trimmedId);
    while (_mcpUiModelContexts.length >= kMcpUiMaxModelContextApps) {
      _mcpUiModelContexts.remove(_mcpUiModelContexts.keys.first);
    }
    _mcpUiModelContexts[trimmedId] = McpUiModelContext(
      appId: trimmedId,
      title: title,
      content: boundedBlocks,
      updatedAt: _clock(),
    );
    _update((s) => s.copyWith(mcpUiModelContexts: mcpUiModelContexts));
  }

  void clearMcpUiModelContext([String? appId]) {
    if (_disposed) return;
    if (appId == null) {
      if (_mcpUiModelContexts.isEmpty) return;
      _mcpUiModelContexts.clear();
    } else {
      if (_mcpUiModelContexts.remove(appId.trim()) == null) return;
    }
    _update((s) => s.copyWith(mcpUiModelContexts: mcpUiModelContexts));
  }

  void _subscribeCapabilityRequests() {
    _capabilityRequestsSub?.cancel();
    // The capability service (not this controller) is the sole subscriber of
    // `serverRequests`: it is the only place that answers fs/terminal/
    // permission requests, so there is exactly one responder per request.
    // This controller only mirrors the shared registry's current pending
    // requests for this session into UI-facing state.
    final capabilityService = attachment.capabilityService;
    if (capabilityService != null) {
      _onCapabilityRequestsChanged(capabilityService.registry.requests);
      _capabilityRequestsSub = capabilityService.registry.changes.listen(
        _onCapabilityRequestsChanged,
      );
    }
  }

  static bool _fitsPathBudget(String path, int bytes) =>
      path.length <= bytes && utf8.encode(path).length <= bytes;

  static List<String> _boundedChildDirectories(Object value) {
    if (value is! List || value.length > kAcpMaxAdditionalDirectories) {
      return const [];
    }
    var remaining = 32768;
    final directories = <String>[];
    for (final path in value) {
      if (path is! String || path.length > remaining || path.length > 8192) {
        return const [];
      }
      final size = utf8.encode(path).length;
      if (size > 8192 || size > remaining) return const [];
      remaining -= size;
      directories.add(path);
    }
    return directories;
  }

  /// Whether [child], which an update of the owned session [announcedBy]
  /// names as its subagent, is a child of this conversation. A child seen
  /// for the first time is taken unless another conversation on the bridge
  /// has it.
  bool _admitChild(
    String child, {
    required String announcedBy,
    AcpPermissionPolicy? permissionPolicyOverride,
  }) {
    if (child.isEmpty || child == _key.acpSessionId || child == announcedBy) {
      return false;
    }
    final parent = _childParents[child];
    if (parent != null) {
      if (parent != announcedBy) return false;
      if (permissionPolicyOverride != null) {
        final existing = _childPermissionOverrides[child];
        if (existing == null ||
            permissionPolicyOverride.index < existing.index) {
          _childPermissionOverrides[child] = permissionPolicyOverride;
          for (final trackedChild in _childParents.keys) {
            attachment.capabilityService?.setSessionPermissionPolicy(
              trackedChild,
              _effectiveChildPermissionPolicy(trackedChild),
            );
          }
        }
      }
      return true;
    }
    final claimed = _manager._controllers.values.any(
      (other) =>
          !identical(other, this) &&
          identical(other.attachment, attachment) &&
          other._ownsSession(child),
    );
    if (_childParents.length >= 256 || claimed) return false;
    _childParents[child] = announcedBy;
    if (permissionPolicyOverride != null) {
      _childPermissionOverrides[child] = permissionPolicyOverride;
    }
    attachment.capabilityService?.setSessionPermissionPolicy(
      child,
      _effectiveChildPermissionPolicy(child),
    );
    final registry = attachment.capabilityService?.registry;
    if (registry != null && registry.requests.isNotEmpty) {
      scheduleMicrotask(() {
        if (!_disposed) _onCapabilityRequestsChanged(registry.requests);
      });
    }
    return true;
  }

  void _onSessionUpdate(
    AcpSessionNotification rawNotification, {
    int? receivedRequests,
  }) {
    var notification = rawNotification;
    final copilotBridge = _ensureCopilotBridge();
    if (copilotBridge != null) {
      final transformed = copilotBridge.transformSessionNotification(
        notification,
      );
      if (!identical(transformed, notification)) {
        notification = transformed;
        if (notification.update case final AcpToolCallUpdate enrichedTool) {
          attachment.capabilityService?.observeToolCallUpdate(
            notification.sessionId,
            enrichedTool,
          );
        }
      }
    }
    _onLoadReplayActivity?.call(notification);
    if (notification.update case AcpActivityUpdate(
      kind: 'subagent_update',
      :final fields,
      :final isOfRemovedSubagent,
    )) {
      final child = AcpJson.identifier(fields, 'sessionId');
      if (child == null) return;
      final parent = _childParents[child];
      if (!_admitChild(
        child,
        announcedBy: notification.sessionId,
        permissionPolicyOverride: _subagentPermissionOverride(fields),
      )) {
        return;
      }
      final historical = _isActivelyLoadingSession;
      if (isOfRemovedSubagent) {
        _rememberRewoundChildren({child});
        _childrenBackInLoad?.remove(child);
      } else if (historical) {
        if (_rewoundChildren.contains(child)) _childrenBackInLoad?.add(child);
      } else if (_isRewoundChild(notification.sessionId)) {
        _rememberRewoundChildren({child});
      }
      if (_isRewoundChild(child)) {
        final reported = AcpJson.objectField(fields, 'state');
        if (!notification.isReplay && reported?['state'] == 'idle') {
          _settleIdleChildRequests(child, reported, receivedRequests);
        }
        return;
      }
      if (fields.containsKey('title') || fields.containsKey('description')) {
        if (historical) {
          final target = _loadingChildLabels;
          if (target != null) {
            final base =
                target[child] ?? _loadingTimelineBuilder?.childLabels[child];
            _putBoundedChildLabel(
              target,
              child,
              _patchChildLabel(base, fields),
            );
          }
        } else if (notification.isReplay &&
            !_state.childStates.containsKey(child)) {
          _rememberChildLabel(
            child,
            _patchChildLabel(_childLabels[child], fields),
          );
        }
      }
      // Replayed and loaded state and capabilities are history: only a live
      // update (including the bridge's unsequenced association snapshot) can
      // confirm work or permit a cancel.
      if (!historical &&
          !notification.isReplay &&
          (fields.containsKey('state') ||
              fields.containsKey('title') ||
              fields.containsKey('description') ||
              fields.containsKey('capabilities'))) {
        final previous = _state.childStates[child];
        // Never hydrate from an in-flight load's staged labels before the load
        // confirms success; if a live update arrives in the same read as the
        // load response, defer hydration until `_loadExistingSession` commits.
        final committed = previous != null
            ? (title: previous.title, description: previous.description)
            : (_timelineBuilder.childLabels[child] ?? _childLabels[child]);
        if (_deferredLoadLabelFields case final deferred?) {
          final existing = deferred[child];
          final needsTitle =
              !fields.containsKey('title') &&
              (existing?.needsTitle ?? previous == null);
          final needsDescription =
              !fields.containsKey('description') &&
              (existing?.needsDescription ?? previous == null);
          if (needsTitle || needsDescription) {
            deferred[child] = (
              needsTitle: needsTitle,
              needsDescription: needsDescription,
            );
          } else {
            deferred.remove(child);
          }
        }
        final reported = AcpJson.objectField(fields, 'state');
        final state = reported?['state'];
        if (state == 'idle') {
          _settleIdleChildRequests(child, reported, receivedRequests);
        }
        final idleUsage = state == 'idle'
            ? AcpTokenUsage.tryFromJson(reported?['usage'])
            : null;
        final hasStateField = fields.containsKey('state');
        final status = !hasStateField
            ? previous?.status ?? 'unknown'
            : switch (state) {
                'running' => 'running',
                'idle' => 'idle',
                'requires_action' => 'requires_action',
                _ => 'unknown',
              };
        final label = _patchChildLabel(committed, fields);
        _rememberChildLabel(child, label);
        final nextChildStates = <String, AcpChildActivity>{
          ..._state.childStates,
          child: (
            title: label.title,
            description: label.description,
            status: status,
            // Replaced as a whole; only an object `cancel` permits it.
            canCancel: fields.containsKey('capabilities')
                ? (AcpJson.objectField(fields, 'capabilities')?['cancel']
                      is Map)
                : previous?.canCancel ?? false,
            stopping: (previous?.stopping ?? false) && _isChildWorking(status),
          ),
        };
        Map<String, AcpTokenUsage>? nextChildUsages;
        if (idleUsage != null) {
          nextChildUsages = {..._state.childUsages, child: idleUsage};
        } else if (hasStateField &&
            ((state == 'idle' &&
                    previous != null &&
                    _isChildWorking(previous.status)) ||
                state == null) &&
            _state.childUsages.containsKey(child)) {
          nextChildUsages = Map<String, AcpTokenUsage>.of(_state.childUsages)
            ..remove(child);
        }
        Map<String, AcpLiveTool>? nextLiveTools;
        if (hasStateField &&
            status == 'idle' &&
            _state.liveTools.values.any((tool) => tool.sessionId == child)) {
          nextLiveTools = {
            for (final entry in _state.liveTools.entries)
              if (entry.value.sessionId != child) entry.key: entry.value,
          };
        }
        _state = _state.copyWith(
          childStates: nextChildStates,
          childUsages: nextChildUsages,
          liveTools: nextLiveTools,
        );
      }
      if (!historical && fields.containsKey('cwd')) {
        _childCwds.remove(child);
        if (fields['cwd'] case final Object value) {
          _childCwds[child] = value is String && _fitsPathBudget(value, 8192)
              ? value
              : '';
        }
      }
      if (!historical && fields.containsKey('additionalDirectories')) {
        _childDirectories.remove(child);
        if (fields['additionalDirectories'] case final Object value) {
          _childDirectories[child] = _boundedChildDirectories(value);
        }
      }
      if (parent == null ||
          fields.containsKey('cwd') ||
          fields.containsKey('additionalDirectories')) {
        _syncAllowedRoots();
      }
    }
    if (notification.update case final AcpToolCallUpdate update
        when !notification.isReplay &&
            !_isActivelyLoadingSession &&
            !_isRewoundChild(notification.sessionId)) {
      _recordLiveTool(notification.sessionId, update);
    }
    // A turn can end while the connection is broken. The end is then replayed.
    final isLive =
        !_isActivelyLoadingSession &&
        (!notification.isReplay ||
            (notification.update is AcpStateUpdate &&
                notification.sessionId == _key.acpSessionId &&
                _followsRootState));
    if (notification.sessionId == _key.acpSessionId && isLive) {
      _observeLiveRootSteerUpdate(notification.update);
      if (notification.update case final AcpStateUpdate stateUpdate) {
        _onLiveRootStateUpdate(stateUpdate);
      }
    }
    final hadAgentTurnBeforeObserve = _backgroundWork.state.agentTurn;
    if (isLive &&
        _backgroundWork.observe(
          scope: _childScope(notification.sessionId),
          sessionId: notification.sessionId,
          update: notification.update,
          promptOpen: _isPromptOpen,
        )) {
      if (hadAgentTurnBeforeObserve != _backgroundWork.state.agentTurn) {
        _unpromptedTurnGeneration++;
      }
      _state = _state.copyWith(backgroundWork: _effectiveBackgroundWork());
    }
    // Classify a suggestion list on arrival: the update pump can apply it
    // after the load response has already ended the load, and a replayed or
    // loaded list describes an earlier state of the conversation.
    if (notification.update is AcpPromptSuggestionsUpdate &&
        (notification.isReplay ||
            attachment.client.connection.isLoadingSession(
              notification.sessionId,
            ) ||
            _isActivelyLoadingSession)) {
      return;
    }
    _enqueueTimelineUpdate(notification);
  }

  bool _isPriorTurnActiveForSteer(_PendingV2Turn steerTurn) {
    final priorTurn = steerTurn.priorV2Turn;
    if (priorTurn != null) {
      return identical(_pendingV2Turn, priorTurn) &&
          !priorTurn.completer.isCompleted &&
          priorTurn.bufferedFastIdleOutcome == null;
    }
    return _detachedTurnInFlight &&
        !_detachedTurnObservedIdle &&
        !steerTurn.sawPriorForegroundIdle;
  }

  void _observeLiveRootSteerUpdate(AcpSessionUpdate update) {
    final pendingSteer = _pendingV2SteerTurn;
    if (pendingSteer == null ||
        pendingSteer.completer.isCompleted ||
        !identical(pendingSteer.attachment, attachment)) {
      return;
    }
    switch (update) {
      case AcpMessageUpdate(kind: 'user_message'):
        if (acpMetaIsSubagentTurn(update.meta) || !update.hasContent) return;
        final priorTurnActive = _isPriorTurnActiveForSteer(pendingSteer);
        final messageId = update.messageId;
        if (messageId.isNotEmpty) {
          final authoritativeMapped =
              _remoteToLocalUserMessageIds['${_key.acpSessionId}\u0000$messageId'];
          final mapped =
              authoritativeMapped ??
              _timelineBuilder.localUserMessageIdForEchoedRemoteId(messageId);
          final isKnownPrior =
              (mapped != null && mapped != pendingSteer.steerLocalMessageId) ||
              (mapped != pendingSteer.steerLocalMessageId &&
                  pendingSteer.isKnownPriorRemoteMessageId(messageId));
          if (isKnownPrior) {
            pendingSteer.observeKnownPriorUserMessage(
              update.content,
              localMessageId: mapped,
              remoteId: messageId,
              authoritative: authoritativeMapped != null,
              priorTurnActive: priorTurnActive,
            );
            return;
          }
        }
        if (pendingSteer.observeUserMessageEcho(
          update.content,
          remoteId: messageId,
          priorTurnActive: priorTurnActive,
        )) {
          pendingSteer.markConsumedBySteerEcho(
            priorTurnActive: priorTurnActive,
          );
        }
      case AcpContentChunkUpdate(kind: 'user_message_chunk'):
        if (acpMetaIsSubagentTurn(update.meta)) return;
        final priorTurnActive = _isPriorTurnActiveForSteer(pendingSteer);
        final messageId = update.messageId;
        if (messageId != null && messageId.isNotEmpty) {
          final authoritativeMapped =
              _remoteToLocalUserMessageIds['${_key.acpSessionId}\u0000$messageId'];
          final mapped =
              authoritativeMapped ??
              _timelineBuilder.localUserMessageIdForEchoedRemoteId(messageId);
          final isKnownPrior =
              (mapped != null && mapped != pendingSteer.steerLocalMessageId) ||
              (mapped != pendingSteer.steerLocalMessageId &&
                  pendingSteer.isKnownPriorRemoteMessageId(messageId));
          if (isKnownPrior) {
            pendingSteer.observeKnownPriorChunkEcho(
              update.content,
              localMessageId: mapped,
              remoteId: messageId,
              authoritative: authoritativeMapped != null,
              priorTurnActive: priorTurnActive,
            );
            return;
          }
        }
        if (pendingSteer.observeUserMessageChunkEcho(
          update.content,
          messageId,
          priorTurnActive: priorTurnActive,
        )) {
          pendingSteer.markConsumedBySteerEcho(
            priorTurnActive: priorTurnActive,
          );
        }
      case AcpMessageUpdate():
      case AcpContentChunkUpdate():
      case AcpToolCallUpdate():
      case AcpToolCallContentChunkUpdate():
        if (!acpMetaIsSubagentTurn(update.meta)) {
          pendingSteer.clearPriorTurnPendingEcho();
        }
      default:
        break;
    }
  }

  /// The transport can still be holding this prompt while the chat catches
  /// up. Even a live idle after the replay boundary then ends an older turn.
  bool _wasUntaken(_PendingV2Turn turn) =>
      turn.attachment.promptDelivery(
        _key.acpSessionId,
        requestId: turn.requestId,
      ) ==
      AcpInputDelivery.notSent;

  void _onLiveRootStateUpdate(AcpStateUpdate update) {
    _liveRootExecutionState = update.state;
    final pending = _pendingV2Turn;
    final matchesPending =
        pending != null &&
        !pending.completer.isCompleted &&
        identical(pending.attachment, attachment);
    final pendingSteer = _pendingV2SteerTurn;
    final matchesSteer =
        pendingSteer != null &&
        !pendingSteer.completer.isCompleted &&
        !pendingSteer.consumedByPriorTurn &&
        identical(pendingSteer.attachment, attachment);
    final priorTurnSupersededBySteer =
        matchesPending &&
        pending.bufferedFastIdleOutcome != null &&
        pendingSteer != null &&
        !pendingSteer.consumedByPriorTurn &&
        identical(pendingSteer.attachment, attachment) &&
        identical(pendingSteer.priorV2Turn, pending) &&
        (pendingSteer.inserted || pendingSteer.sent);

    if (update.state == AcpSessionExecutionState.running ||
        update.state == AcpSessionExecutionState.requiresAction) {
      if (_detachedTurnInFlight && _pendingV2SteerTurn == null) {
        _detachedTurnObservedIdle = false;
      }
      if (matchesPending &&
          !priorTurnSupersededBySteer &&
          !pending.inserted &&
          pending.sent &&
          (!pending.wasForegroundActiveAtDispatch ||
              pending.sawPriorForegroundIdle)) {
        // A fresh running transition before ack proves any earlier idle was
        // not the completion of this prompt.
        pending.bufferedFastIdleOutcome = null;
      }
      if ((!matchesPending || priorTurnSupersededBySteer) &&
          matchesSteer &&
          !pendingSteer.inserted &&
          pendingSteer.sent &&
          (!pendingSteer.wasForegroundActiveAtDispatch ||
              pendingSteer.sawPriorForegroundIdle)) {
        pendingSteer.bufferedFastIdleOutcome = null;
      }
      return;
    }

    if (update.state != AcpSessionExecutionState.idle) return;
    if (_detachedTurnInFlight && !matchesPending) {
      _detachedTurnObservedIdle = true;
    }
    // A turn sent from here, a steer included, ends below.
    if (!matchesPending && !matchesSteer) _onTurnEndHint();

    if (matchesPending || matchesSteer) {
      final outcome =
          update.stopReason == AcpStopReason.error && update.error != null
          ? _V2TurnOutcome.error(
              AcpRemoteException(
                code: update.error!.code,
                message: update.error!.message,
                data: update.error!.data,
              ),
            )
          : _V2TurnOutcome.result(
              AcpPromptResult(
                stopReason: update.stopReason ?? AcpStopReason.endTurn,
                usage: update.usage,
                meta: update.meta,
                extensions: update.extensions,
              ),
            );
      if (matchesPending && !priorTurnSupersededBySteer) {
        if (pending.inserted) {
          _pendingV2Turn = null;
          pending.settle(outcome);
          return;
        }
        if (!pending.sent) {
          // Request has not started writing yet, so this idle belongs to prior
          // work rather than the prompt being dispatched.
        } else if (pending.wasForegroundActiveAtDispatch &&
            !pending.sawPriorForegroundIdle) {
          // Earlier foreground work was active at dispatch; its idle settles
          // that earlier work and must not complete the newly queued prompt
          // awaiting insertion.
          pending.sawPriorForegroundIdle = true;
        } else if (_wasUntaken(pending)) {
          // Another turn ended.
        } else {
          // Genuine fast idle after our prompt left the client (and after any
          // prior foreground work already went idle). Buffer until the async
          // ack confirms insertion so synchronous results or RPC errors stay
          // intact.
          pending.bufferedFastIdleOutcome = outcome;
          return;
        }
      } else if (matchesSteer) {
        if (pendingSteer.inserted) {
          pendingSteer.settle(outcome);
          return;
        }
        if (pendingSteer.wasForegroundActiveAtDispatch &&
            !pendingSteer.sawPriorForegroundIdle) {
          // Earlier detached foreground work went idle before our steer prompt
          // started its own turn.
          pendingSteer.sawPriorForegroundIdle = true;
        } else if (pendingSteer.sent && !_wasUntaken(pendingSteer)) {
          pendingSteer.bufferedFastIdleOutcome = outcome;
          return;
        }
      }
    }
    if (update.stopReason == AcpStopReason.error && update.error != null) {
      final mapped = _mapClientError(
        AcpRemoteException(
          code: update.error!.code,
          message: update.error!.message,
          data: update.error!.data,
        ),
      );
      _update(
        (s) => s.copyWith(error: mapped, lastStopReason: AcpStopReason.error),
      );
    }
  }

  static AcpChildLabel _patchChildLabel(
    AcpChildLabel? base,
    Map<String, Object?> fields,
  ) => (
    title: fields.containsKey('title')
        ? _activityTitle(fields['title'])
        : base?.title,
    description: fields.containsKey('description')
        ? _activityTitle(fields['description'])
        : base?.description,
  );

  void _rememberChildLabel(String child, AcpChildLabel label) =>
      _putBoundedChildLabel(_childLabels, child, label);

  static void _putBoundedChildLabel(
    Map<String, AcpChildLabel> target,
    String child,
    AcpChildLabel label,
  ) {
    target.remove(child);
    if (target.length >= 256) target.remove(target.keys.first);
    target[child] = label;
  }

  /// Withdraws what a subagent still asked once it stopped.
  void _settleIdleChildRequests(
    String child,
    AcpJsonMap? reported,
    int? receivedRequests,
  ) {
    if (child.startsWith(kAcpCopilotTaskSessionPrefix)) {
      attachment.capabilityService?.clearTrackedToolCalls(child);
    }
    if (reported?['stopReason'] == 'cancelled') {
      attachment.client.cancelBufferedSessionRequests(
        child,
        through: receivedRequests ?? attachment.client.receivedRequestCount,
      );
      unawaited(attachment.capabilityService?.cancelSessionRequests(child));
    }
  }

  /// Whether a rewind removed [sessionId], a subagent's session, and no load
  /// brought it back.
  bool _isRewoundChild(String sessionId) =>
      _rewoundChildren.contains(sessionId) &&
      !(_childrenBackInLoad?.contains(sessionId) ?? false);

  static AcpSessionState _withoutChildren(
    AcpSessionState state,
    Set<String> children,
  ) => children.isEmpty
      ? state
      : state.copyWith(
          childStates: Map.of(state.childStates)
            ..removeWhere((id, _) => children.contains(id)),
          childUsages: Map.of(state.childUsages)
            ..removeWhere((id, _) => children.contains(id)),
          liveTools: Map.of(state.liveTools)
            ..removeWhere((_, tool) => children.contains(tool.sessionId)),
        );

  void _rememberRewoundChildren(Set<String> children) {
    _rewoundChildren.addAll(children);
    while (_rewoundChildren.length > 256) {
      _rewoundChildren.remove(_rewoundChildren.first);
    }
  }

  static Set<String> _childrenInTimeline(AcpTimelineBuilder timeline) => {
    for (final entry in timeline.snapshot().entries)
      if (entry is AcpActivityRecord && entry.kind == 'child') entry.id,
  };

  /// [children] and every subagent below them.
  Set<String> _withDescendants(Set<String> children) {
    final all = {...children};
    if (all.isEmpty) return all;
    for (var grew = true; grew;) {
      grew = false;
      for (final MapEntry(key: child, value: parent) in _childParents.entries) {
        if (all.contains(parent) && all.add(child)) grew = true;
      }
    }
    return all;
  }

  static bool _isChildWorking(String status) =>
      status == 'running' || status == 'requires_action';

  static String? _activityTitle(Object? value) {
    if (value is! String || value.trim().isEmpty) return null;
    return value.length > 256 ? '${utf16Prefix(value, 255)}…' : value;
  }

  void _recordLiveTool(String sessionId, AcpToolCallUpdate update) {
    if (update.toolCallId.isEmpty) return;
    final id = acpScopedToolId(_childScope(sessionId), update.toolCallId);
    final previous = _state.liveTools[id];
    final status =
        update.status?.value ??
        previous?.status ??
        (update.isInitial ? 'pending' : null);
    if (status != 'pending' && status != 'in_progress') {
      if (previous != null) {
        _state = _state.copyWith(
          liveTools: Map.of(_state.liveTools)..remove(id),
        );
      }
      return;
    }
    var terminalIds = previous?.terminalIds ?? const <String>{};
    if (update.content case final content?) {
      // The ACP client creates terminals before their IDs can be referenced.
      // Intersect with its bounded registry before retaining any IDs.
      final running = {
        for (final terminal in _manager.runningTerminals(_key))
          if (terminal.sessionId == sessionId) terminal.terminalId,
      };
      terminalIds = {
        if (running.isNotEmpty)
          for (final reference in content.whereType<AcpToolTerminal>())
            if (running.contains(reference.terminalId)) reference.terminalId,
      };
    }
    final next = AcpLiveTool(
      sessionId: sessionId,
      title: _activityTitle(update.title) ?? previous?.title ?? 'Tool call',
      status: status!,
      terminalIds: terminalIds,
      startedAt: previous?.startedAt ?? _manager._clock(),
    );
    if (previous == next) return;
    final tools = Map.of(_state.liveTools);
    if (previous == null &&
        tools.length >= const AcpTimelineLimits().maxEntries) {
      tools.remove(tools.keys.first);
    }
    _state = _state.copyWith(liveTools: tools..[id] = next);
  }

  bool _isRootOutputNotification(AcpSessionNotification notification) {
    final update = notification.update;
    return notification.sessionId == _key.acpSessionId &&
        (update is AcpToolCallUpdate ||
            update is AcpToolCallContentChunkUpdate ||
            update is AcpTerminalUpdate ||
            update is AcpTerminalOutputChunkUpdate ||
            update.kind == 'agent_message_chunk' ||
            update.kind == 'agent_thought_chunk' ||
            update.kind == 'agent_message' ||
            update.kind == 'agent_thought');
  }

  bool _isRoutineStreamingContentChunk(AcpSessionNotification notification) {
    if (notification.isReplay ||
        _loadingTimelineBuilder != null ||
        _isActivelyLoadingSession ||
        _historyReplayPublicationHeld) {
      return false;
    }
    return notification.update is AcpContentChunkUpdate ||
        notification.update is AcpToolCallContentChunkUpdate ||
        notification.update is AcpTerminalOutputChunkUpdate;
  }

  void _enqueueTimelineUpdate(AcpSessionNotification notification) {
    // Judged on arrival: publication may be held for other reasons, such as
    // reattaching to a running turn, while its new output is still live.
    if (_loadingTimelineBuilder != null || _isActivelyLoadingSession) {
      _loadNotifications[notification] = true;
      _historicalNotifications[notification] = true;
    } else if (notification.isReplay) {
      _historicalNotifications[notification] = true;
    }
    if (_isRootOutputNotification(notification)) {
      _rootOutputRevision++;
      if (_handoffDeliveryInFlight) {
        _handoffDeliveryInFlight = false;
        _shareWaitingPrompts();
      }
    }
    _pendingSessionUpdates.addLast(notification);
    _sessionUpdatesEnqueued += 1;
    _scheduleSessionUpdatePump(
      immediate: !_isRoutineStreamingContentChunk(notification),
    );
  }

  void _scheduleSessionUpdatePump({bool immediate = true}) {
    if (_disposed) return;
    if (_sessionUpdatePumpFuture != null) {
      if (immediate && _sessionUpdateCoalesceTimer != null) {
        _sessionUpdateCoalesceTimer!.cancel();
        _sessionUpdateCoalesceTimer = null;
      }
      return;
    }
    final coalesceInterval = _manager._streamCoalesceInterval;
    if (immediate || coalesceInterval <= Duration.zero) {
      _sessionUpdateCoalesceTimer?.cancel();
      _sessionUpdateCoalesceTimer = null;
      _startSessionUpdatePump();
      return;
    }
    // Frame-aligned leading + trailing coalescing for routine streaming
    // content chunks: emit immediately on the leading edge after an idle gap,
    // and coalesce rapid follow-up chunks onto a single trailing timer.
    if (!_streamCoalesceWatch.isRunning) {
      _streamCoalesceWatch.start();
    }
    final elapsed = _streamCoalesceWatch.elapsed;
    final lastPumpElapsed = _lastStreamPumpElapsed;
    if (lastPumpElapsed == null ||
        elapsed - lastPumpElapsed >= coalesceInterval) {
      _sessionUpdateCoalesceTimer?.cancel();
      _sessionUpdateCoalesceTimer = null;
      _startSessionUpdatePump();
      return;
    }
    if (_sessionUpdateCoalesceTimer?.isActive ?? false) return;
    final remaining = coalesceInterval - (elapsed - lastPumpElapsed);
    _sessionUpdateCoalesceTimer = Timer(
      remaining > Duration.zero ? remaining : Duration.zero,
      () {
        _sessionUpdateCoalesceTimer = null;
        if (_disposed || _sessionUpdatePumpFuture != null) return;
        if (_pendingSessionUpdates.isNotEmpty ||
            _pendingBridgeSessionSetups.isNotEmpty) {
          _startSessionUpdatePump();
        }
      },
    );
  }

  void _startSessionUpdatePump() {
    if (!_streamCoalesceWatch.isRunning) {
      _streamCoalesceWatch.start();
    }
    _lastStreamPumpElapsed = _streamCoalesceWatch.elapsed;
    // Defer one microtask so a synchronous replay burst coalesces into this
    // bounded queue instead of doing all timeline work inside the transport's
    // stream callback.
    _sessionUpdatePumpFuture = Future<void>.microtask(_pumpSessionUpdates);
  }

  Future<void> _pumpSessionUpdates() async {
    // Bound this pump to the notifications present when it starts. Updates
    // arriving from a still-running turn form the next pump, so reconnect can
    // await its replay high-water mark without starving on live output.
    final targetAppliedCount = _sessionUpdatesEnqueued;
    final coalesceResetEpoch = _streamCoalesceResetEpoch;
    final burst = Stopwatch()..start();
    var updateCount = 0;
    var unpublishedCount = 0;
    var yieldCount = 0;
    final leavePace = _backgroundIngest ? BackgroundIngestPace.enter() : null;
    _coalescingSessionUpdateNotifications = true;
    try {
      _drainDueBridgeSessionSetups();
      while (_sessionUpdatesApplied < targetAppliedCount &&
          _pendingSessionUpdates.isNotEmpty &&
          !_disposed) {
        final turn = Stopwatch()..start();
        var turnCount = 0;
        var turnHadToolUpdate = false;
        do {
          final notification = _pendingSessionUpdates.removeFirst();
          if (notification.update is AcpToolCallUpdate) {
            turnHadToolUpdate = true;
          }
          _applyPendingSessionUpdate(notification);
          _drainDueBridgeSessionSetups();
          updateCount += 1;
          unpublishedCount += 1;
          turnCount += 1;
        } while (_sessionUpdatesApplied < targetAppliedCount &&
            _pendingSessionUpdates.isNotEmpty &&
            turnCount < _sessionUpdateTurnMaxCount &&
            turn.elapsed <
                (_backgroundIngest
                    ? _backgroundSessionUpdateTurnTimeBudget
                    : _sessionUpdateTurnTimeBudget));
        if (_sessionUpdatesApplied < targetAppliedCount) {
          if (!_historyReplayPublicationHeld &&
              !_disposed &&
              !_holdsMissed &&
              turnHadToolUpdate) {
            _state = _state.copyWith(timeline: _timelineBuilder.snapshot());
            _managerNotificationPending = false;
            unpublishedCount = 0;
            _manager._onControllerChanged(this);
          }
          yieldCount += 1;
          // Only the updates applied here wait for one snapshot. A prompt that
          // finishes during the pause has to show as idle by the time its
          // caller hears of it.
          _coalescingSessionUpdateNotifications = false;
          await Future<void>.delayed(
            _backgroundIngest
                ? BackgroundIngestPace.pause(_backgroundSessionUpdatePause)
                : Duration.zero,
          );
          _coalescingSessionUpdateNotifications = true;
        }
      }
      // Apply replay chronologically off-screen for protocol correctness, then
      // publish one complete immutable snapshot. The first transcript frame can
      // therefore mount the final tail instead of visibly walking from the
      // oldest history toward the newest message.
    } finally {
      leavePace?.call();
      _coalescingSessionUpdateNotifications = false;
      if ((unpublishedCount > 0 || _managerNotificationPending) && !_disposed) {
        if (_historyReplayPublicationHeld) {
          _managerNotificationPending = true;
        } else {
          if (coalesceResetEpoch == _streamCoalesceResetEpoch) {
            if (!_streamCoalesceWatch.isRunning) {
              _streamCoalesceWatch.start();
            }
            _lastStreamPumpElapsed = _streamCoalesceWatch.elapsed;
          }
          _state = _state.copyWith(timeline: _timelineBuilder.snapshot());
          _managerNotificationPending = false;
          _manager._onControllerChanged(this);
        }
      }
      _sessionUpdatePumpFuture = null;
      if ((_pendingSessionUpdates.isNotEmpty ||
              _pendingBridgeSessionSetups.isNotEmpty) &&
          !_disposed) {
        final onlyRoutineChunks =
            _pendingBridgeSessionSetups.isEmpty &&
            _pendingSessionUpdates.every(_isRoutineStreamingContentChunk);
        _scheduleSessionUpdatePump(immediate: !onlyRoutineChunks);
      }
      if (yieldCount > 0) {
        _diagnostics.debug(
          'acp.session',
          'update_burst_drained',
          fields: {
            'updateCount': updateCount,
            'yieldCount': yieldCount,
            'durationMs': burst.elapsedMilliseconds,
          },
        );
      }
    }
  }

  /// Applies [notification], which was taken from the queue. It counts as
  /// applied even when that fails: a setup queued behind it would otherwise
  /// reschedule the pump forever.
  void _applyPendingSessionUpdate(AcpSessionNotification notification) {
    try {
      _applySessionUpdate(notification);
    } finally {
      _sessionUpdatesApplied += 1;
    }
  }

  /// Applies every already-received update now, so a pump that yielded
  /// mid-burst cannot land the previous turn's tail after a turn boundary.
  void _applyReceivedSessionUpdates() {
    _sessionUpdateCoalesceTimer?.cancel();
    _sessionUpdateCoalesceTimer = null;
    _lastStreamPumpElapsed = null;
    _streamCoalesceResetEpoch += 1;
    final coalescing = _coalescingSessionUpdateNotifications;
    _coalescingSessionUpdateNotifications = true;
    try {
      _drainDueBridgeSessionSetups();
      while (_pendingSessionUpdates.isNotEmpty) {
        _applyPendingSessionUpdate(_pendingSessionUpdates.removeFirst());
        _drainDueBridgeSessionSetups();
      }
    } finally {
      _coalescingSessionUpdateNotifications = coalescing;
    }
  }

  /// Applies any queued updates and snapshots the timeline so callers that
  /// drain outside [_pumpSessionUpdates] do not leave timeline entries
  /// unpublished.
  void _flushPendingSessionUpdates() {
    if (_pendingSessionUpdates.isEmpty && _pendingBridgeSessionSetups.isEmpty) {
      return;
    }
    _applyReceivedSessionUpdates();
    if (!_historyReplayPublicationHeld && !_disposed) {
      _state = _state.copyWith(timeline: _timelineBuilder.snapshot());
    }
  }

  void _scheduleRecentPersistence() {
    // A session attached in the background enters recents once opened.
    if (!openedByUser) return;
    _recentPersistTimer?.cancel();
    _recentPersistTimer = Timer(
      const Duration(milliseconds: 500),
      () => unawaited(_manager._recordRecent(_state)),
    );
  }

  void _finishHistoryReplayPublication() {
    // A chat that opens anew shows its old copy until all of it is ready.
    if (!_historyReplayPublicationHeld || _beforeReopen != null) return;
    _lastStreamPumpElapsed = null;
    _streamCoalesceResetEpoch += 1;
    _state = _state.copyWith(timeline: _timelineBuilder.snapshot());
    _historyReplayPublicationHeld = false;
    _syncActiveModelMetadata(fromRemote: true);
  }

  Future<void> _drainHistoryReplayNotifications() async {
    var stableTurns = 0;
    for (var turn = 0; turn < 64 && stableTurns < 2; turn++) {
      if (_sessionUpdateCoalesceTimer != null) {
        _sessionUpdateCoalesceTimer!.cancel();
        _sessionUpdateCoalesceTimer = null;
        if (_pendingSessionUpdates.isNotEmpty ||
            _pendingBridgeSessionSetups.isNotEmpty) {
          _scheduleSessionUpdatePump();
        }
      }
      await Future<void>.delayed(Duration.zero);
      final pump = _sessionUpdatePumpFuture;
      if (pump != null) await pump;
      final appliedThroughHighWater =
          _sessionUpdatesApplied == _sessionUpdatesEnqueued &&
          _pendingSessionUpdates.isEmpty &&
          _pendingBridgeSessionSetups.isEmpty &&
          _sessionUpdatePumpFuture == null &&
          _sessionUpdateCoalesceTimer == null;
      if (appliedThroughHighWater) {
        stableTurns += 1;
      } else {
        stableTurns = 0;
      }
    }
    _lastStreamPumpElapsed = null;
    _streamCoalesceResetEpoch += 1;
  }

  String? _remoteIdForLocalUserPrompt(String localMessageId) {
    final prefix = '${_key.acpSessionId}\u0000';
    for (final MapEntry(:key, :value) in _remoteToLocalUserMessageIds.entries) {
      if (value == localMessageId && key.startsWith(prefix)) {
        return key.substring(prefix.length);
      }
    }
    return null;
  }

  void _correlateUserPromptMessageId({
    required String sessionId,
    required String localMessageId,
    required String remoteMessageId,
  }) {
    if (remoteMessageId == localMessageId) return;
    if (sessionId == _key.acpSessionId) {
      final pendingSteer = _pendingV2SteerTurn;
      if (pendingSteer != null) {
        if (localMessageId == pendingSteer.steerLocalMessageId) {
          pendingSteer.bindSteerRemoteMessageId(remoteMessageId);
        } else {
          pendingSteer.bindPriorRemoteMessageId(
            localMessageId,
            remoteMessageId,
          );
        }
      }
    }
    final correlationKey = '$sessionId\u0000$remoteMessageId';
    final alreadyMaterialized = _timelineBuilder.snapshot().entries.any(
      (entry) =>
          entry is AcpMessageEntry &&
          entry.role == AcpMessageRole.user &&
          entry.parentToolCallId == null &&
          entry.messageId == remoteMessageId &&
          entry.content.isNotEmpty,
    );
    if (alreadyMaterialized) {
      _remoteToLocalUserMessageIds.remove(correlationKey);
      final deduped = _timelineBuilder.removeLocalUserPrompt(localMessageId);
      _update((s) => s.copyWith(timeline: deduped));
      return;
    }
    _remoteToLocalUserMessageIds.remove(correlationKey);
    while (_remoteToLocalUserMessageIds.length >=
        _maxCorrelatedUserMessageIds) {
      _remoteToLocalUserMessageIds.remove(
        _remoteToLocalUserMessageIds.keys.first,
      );
    }
    _remoteToLocalUserMessageIds[correlationKey] = localMessageId;
    if (sessionId == _key.acpSessionId) {
      final reconciled = _timelineBuilder.correlatePromptRemoteMessageId(
        localMessageId,
        remoteMessageId,
      );
      if (reconciled != null && !_disposed) {
        _update((s) => s.copyWith(timeline: reconciled));
      }
    }
  }

  AcpSessionUpdate _resolveCorrelatedTimelineUpdate(
    AcpSessionNotification notification,
    AcpTimelineBuilder timeline,
  ) {
    final update = notification.update;
    if (!identical(timeline, _timelineBuilder) ||
        _historicalNotifications[notification] == true ||
        notification.sessionId != _key.acpSessionId ||
        _remoteToLocalUserMessageIds.isEmpty) {
      return update;
    }
    if (update is AcpMessageUpdate && update.kind == 'user_message') {
      final mapped =
          _remoteToLocalUserMessageIds['${notification.sessionId}\u0000${update.messageId}'];
      if (mapped != null) {
        return AcpMessageUpdate(
          kind: update.kind,
          messageId: mapped,
          content: update.content,
          hasContent: update.hasContent,
          meta: update.meta,
          extensions: update.extensions,
        );
      }
    } else if (update is AcpContentChunkUpdate &&
        update.kind == 'user_message_chunk' &&
        update.messageId != null) {
      final mapped =
          _remoteToLocalUserMessageIds['${notification.sessionId}\u0000${update.messageId}'];
      if (mapped != null) {
        return AcpContentChunkUpdate(
          kind: update.kind,
          content: update.content,
          messageId: mapped,
          meta: update.meta,
          extensions: update.extensions,
        );
      }
    }
    return update;
  }

  void _applyUpdateToTimeline(
    AcpSessionNotification notification,
    AcpTimelineBuilder timeline,
  ) => timeline.apply(
    _resolveCorrelatedTimelineUpdate(notification, timeline),
    childSessionId: _childScope(notification.sessionId),
    createSnapshot: false,
    // Only live output gets a time; replayed history carries none.
    recordTimestamps: _historicalNotifications[notification] != true,
  );

  /// Whether [update] can only come from a load: the agent sends what the user
  /// said, though nobody has prompted it since, or starts a tool call that has
  /// already ended here.
  bool _isRepeatedHistory(AcpSessionUpdate update) => switch (update) {
    AcpContentChunkUpdate(kind: 'user_message_chunk', :final meta) ||
    AcpMessageUpdate(
      kind: 'user_message',
      :final meta,
    ) => !acpMetaIsSubagentTurn(meta) && !_timelineBuilder.awaitsEcho(update),
    AcpToolCallUpdate(isInitial: true, :final toolCallId) =>
      _timelineBuilder.hasFinishedToolCall(toolCallId),
    _ => false,
  };

  /// Applies [notification] to the session's state and, unless [toTimeline]
  /// is false, to its timeline.
  void _applySessionUpdate(
    AcpSessionNotification notification, {
    bool toTimeline = true,
  }) {
    final update = notification.update;
    // Sent before the rewind that removed the subagent was applied.
    if (_isRewoundChild(notification.sessionId)) return;
    if (_watchesForReplay &&
        !notification.isReplay &&
        _loadNotifications[notification] != true &&
        notification.sessionId == _key.acpSessionId &&
        _isRepeatedHistory(update)) {
      _repeatsHistory = true;
    }
    final rewinds =
        update is AcpSessionRewoundUpdate &&
        notification.sessionId == _key.acpSessionId &&
        _loadNotifications[notification] != true;
    // Asked before the timeline drops the cursor along with the history. A
    // timeline that a load is about to replace says nothing.
    final asksForRest =
        rewinds && toTimeline && _asksForRewoundRest(update.cursorId);
    final rewoundOutOfSight =
        rewinds &&
        toTimeline &&
        !asksForRest &&
        !_timelineBuilder.isEmpty &&
        !_timelineBuilder.canPlaceCursor(update.cursorId);
    if (rewinds) _rewoundCursorId = update.cursorId;
    final childrenBefore = rewinds && !asksForRest
        ? _childrenInTimeline(_timelineBuilder)
        : const <String>{};
    if (asksForRest) {
      _askForRewoundRest(update.cursorId);
    } else if (toTimeline) {
      // State-only updates never reach a timeline, and a worker stops before
      // anything else written here, so the list stays short.
      if (_historyLoadLateWrites case final late?
          when late.length < _maxHistoryLoadLateWrites &&
              switch (update) {
                AcpContentChunkUpdate() ||
                AcpMessageUpdate() ||
                AcpToolCallUpdate() ||
                AcpToolCallContentChunkUpdate() ||
                AcpTerminalUpdate() ||
                AcpTerminalOutputChunkUpdate() ||
                AcpActivityUpdate() ||
                AcpCursorUpdate() ||
                AcpSessionRewoundUpdate() => true,
                AcpPlanUpdate() => notification.sessionId != _key.acpSessionId,
                _ => false,
              }) {
        late.add((timeline) => _applyUpdateToTimeline(notification, timeline));
      }
      _applyUpdateToTimeline(
        notification,
        _loadingTimelineBuilder ?? _timelineBuilder,
      );
      if (_hasLatePicture(update)) _latePictures.look();
    }
    final rewoundChildren = childrenBefore.isEmpty
        ? childrenBefore
        : _withDescendants(
            childrenBefore.difference(_childrenInTimeline(_timelineBuilder)),
          );
    if (rewoundChildren.isNotEmpty) _rememberRewoundChildren(rewoundChildren);
    if (!notification.isReplay && !_isActivelyLoadingSession) {
      final isChild = notification.sessionId != _key.acpSessionId;
      final safeProviderId = isAcpAppDefinedProviderId(_key.providerId)
          ? _key.providerId
          : 'custom';
      switch (update) {
        case AcpPlanUpdate(:final entries):
          _diagnostics.info(
            'acp.session',
            'plan_update',
            fields: {
              'kind': isChild ? 'child_v1' : 'v1',
              'providerId': safeProviderId,
              'itemCount': entries.length,
            },
          );
        case AcpActivityUpdate(kind: 'plan_update', :final fields):
          final plan = AcpJson.objectField(fields, 'plan');
          final rawPlanType = AcpJson.string(plan ?? const {}, 'type');
          final planType = switch (rawPlanType) {
            'items' || 'markdown' || 'file' => rawPlanType,
            _ => 'unknown',
          };
          final rawEntries = plan?['entries'];
          _diagnostics.info(
            'acp.session',
            'plan_update',
            fields: {
              'kind': isChild ? 'child_v2' : 'v2',
              'planType': planType,
              'providerId': safeProviderId,
              'itemCount': rawEntries is List ? rawEntries.length : 0,
            },
          );
        case AcpActivityUpdate(kind: 'plan_removed'):
          _diagnostics.info(
            'acp.session',
            'plan_update',
            fields: {
              'kind': isChild ? 'child_v2_removed' : 'v2_removed',
              'providerId': safeProviderId,
            },
          );
        default:
          break;
      }
    }
    final remoteModelUpdate =
        notification.sessionId == _key.acpSessionId &&
        (update is AcpConfigOptionsUpdate || update is AcpCurrentModelUpdate);
    final rootPermissionUpdate =
        notification.sessionId == _key.acpSessionId &&
        (update is AcpConfigOptionsUpdate || update is AcpCurrentModeUpdate);
    // A replay describes a past turn. In particular, a historical Auto
    // followed by Default must never raise the active permission policy.
    if (rootPermissionUpdate &&
        _key.providerId == AcpBuiltinProviderIds.antigravity &&
        (_historicalNotifications[notification] == true ||
            notification.isReplay ||
            _isActivelyLoadingSession)) {
      return;
    }
    final previousModePolicy = rootPermissionUpdate
        ? inferAcpModePermissionPolicy(
            _state.configOptions,
            _state.modeState,
            providerId: _key.providerId,
          )
        : null;
    _update(
      (s) {
        var next = s.copyWith(lastActivityAt: _clock());
        if (update is AcpNoticeUpdate) {
          if (update.title.trim().isNotEmpty) {
            next = next.copyWith(notices: _enqueueNotice(next.notices, update));
          }
          return next;
        }
        // Child config, usage and lifecycle updates never change root controls.
        if (notification.sessionId != _key.acpSessionId) return next;
        switch (update) {
          case AcpNoticeUpdate():
          case AcpActivityUpdate():
            break;
          case AcpPlanUpdate(:final entries):
            next = next.copyWith(
              plan: _bounded(entries, _maxSessionListEntries),
            );
          case AcpAvailableCommandsUpdate(:final commands):
            next = next.copyWith(
              availableCommands: _bounded(commands, _maxSessionListEntries),
            );
          case AcpConfigOptionsUpdate(:final options):
            if (!_isActivelyLoadingSession && !notification.isReplay) {
              _sessionSetupChangeCount++;
              _configOptionUpdateCount++;
            }
            final antigravity =
                _key.providerId == AcpBuiltinProviderIds.antigravity;
            final reportsMode =
                antigravity && options.any((option) => option.id == 'mode');
            final previousMode = antigravity ? _modeOption(next) : null;
            final reported = _bounded(
              !reportsMode && previousMode != null
                  ? [previousMode, ...options]
                  : options,
              _maxSessionListEntries,
            );
            // The bridge passes on the agent's answer to a change another
            // device asked for, and names the change. That choice is now the
            // one waiting for the turn to end, in place of one made here.
            if (update.requestedConfig case (:final configId, :final value)?
                when !_isActivelyLoadingSession && !notification.isReplay) {
              _noteConfigChoice(
                configId,
                value,
                reported,
                duringTurn: next.promptStatus != AcpPromptStatus.idle,
              );
            }
            next = next.copyWith(
              configOptions: _configOptionsToShow(reported),
              deferredConfigOptionIds: _deferredConfigValues.keys.toSet(),
            );
            if (reportsMode) {
              final mode = _modeOption(next)?.currentValue;
              final requested = update.requestedConfig?.configId;
              // A peer's unrelated partial reply may carry our existing
              // selector. That is not a fresh confirmation of its value.
              if (mode != null &&
                  mode.isNotEmpty &&
                  (requested == null ||
                      requested == 'mode' ||
                      mode != previousMode?.currentValue)) {
                _currentModeUpdateCount++;
                next = _withReportedMode(next, mode);
              }
            }
          case AcpUsageUpdate():
            next = next.copyWith(usage: update);
          case AcpCurrentModeUpdate(:final modeId):
            final live = !_isActivelyLoadingSession && !notification.isReplay;
            if (live) {
              _sessionSetupChangeCount++;
              _currentModeUpdateCount++;
              if (_key.providerId == AcpBuiltinProviderIds.antigravity &&
                  _modeOption(next)?.offers(modeId) == true) {
                _configOptionUpdateCount++;
              }
            }
            next = _withReportedMode(next, modeId, live: live);
          case AcpCurrentModelUpdate(:final modelId):
            final models = next.modelState;
            if (models != null) {
              next = next.copyWith(
                modelState: _withCurrentModel(models, modelId),
              );
            }
          case AcpSessionInfoUpdate(
            :final hasTitle,
            :final title,
            :final hasUpdatedAt,
            :final updatedAt,
          ):
            final isHistorical =
                notification.isReplay ||
                notification.meta['isReplay'] == true ||
                notification.update.meta['isReplay'] == true ||
                _historicalNotifications[notification] == true;
            var changed = false;
            if (hasTitle) {
              next = title == null
                  ? next.copyWith(clearTitle: true)
                  : next.copyWith(title: title);
              changed = true;
            }
            if (hasUpdatedAt) {
              if (updatedAt == null) {
                // Explicit `updatedAt: null` clears the agent timestamp without
                // making an old session appear newly active locally.
                next = next.copyWith(
                  clearSessionUpdatedAt: true,
                  lastActivityAt: s.lastActivityAt,
                );
                changed = true;
              } else if (!isHistorical) {
                final now = _clock();
                final clamped = updatedAt.isAfter(now) ? now : updatedAt;
                next = next.copyWith(sessionUpdatedAt: clamped);
                changed = true;
              } else {
                next = next.copyWith(lastActivityAt: s.lastActivityAt);
              }
            } else if (isHistorical) {
              next = next.copyWith(lastActivityAt: s.lastActivityAt);
            }
            if (changed) {
              _scheduleRecentPersistence();
            }
          // A replayed or reloaded list is stale: a loaded session starts with
          // none, and the agent sends a fresh list for it.
          // History was dropped on arrival (_onSessionUpdate).
          case AcpPromptSuggestionsUpdate(:final suggestions)
              when !notification.isReplay:
            next = next.copyWith(
              promptSuggestions: suggestions.length <= _maxPromptSuggestions
                  ? suggestions
                  : suggestions.sublist(0, _maxPromptSuggestions),
            );
          case AcpPromptSuggestionsUpdate():
          // The timeline removes the history. Suggestions were for it.
          case AcpSessionRewoundUpdate() when rewinds:
            next = _withoutChildren(next, rewoundChildren).copyWith(
              promptSuggestions: const <AcpPromptSuggestion>[],
              notices: rewoundOutOfSight
                  ? _enqueueNotice(next.notices, _rewoundOutOfSightNotice)
                  : null,
            );
            if (rewoundOutOfSight) {
              _diagnostics.warning('acp.session', 'rewind_not_placed');
            }
          case AcpSessionRewoundUpdate():
          // Cursors are tracked by the timeline, which owns their anchors.
          case AcpCursorUpdate():
          case AcpContentChunkUpdate():
          case AcpMessageUpdate():
          case AcpToolCallUpdate():
          case AcpToolCallContentChunkUpdate():
          case AcpTerminalUpdate():
          case AcpTerminalOutputChunkUpdate():
          case AcpReplayCompleteUpdate():
          case AcpUnknownSessionUpdate():
            break;
          case AcpStateUpdate(
            :final state,
            :final stopReason,
            :final usage,
            :final background,
          ):
            final previousApplied = _appliedRootExecutionState;
            _appliedRootExecutionState = state;
            final distinctTurnCompletedWithoutUsage =
                !notification.isReplay &&
                _historicalNotifications[notification] != true &&
                state == AcpSessionExecutionState.idle &&
                usage == null &&
                (previousApplied == AcpSessionExecutionState.running ||
                    previousApplied == AcpSessionExecutionState.requiresAction);
            if (distinctTurnCompletedWithoutUsage) {
              _hadCompletedTurn = true;
            }
            next = next.copyWith(
              lastTurnUsage: usage,
              clearLastTurnUsage: distinctTurnCompletedWithoutUsage,
              v2BackgroundWork: background == null
                  ? next.v2BackgroundWork
                  : _bounded(background, _maxSessionListEntries),
              lastStopReason: state == AcpSessionExecutionState.idle
                  ? (stopReason ?? next.lastStopReason)
                  : next.lastStopReason,
            );
        }
        return next;
      },
      notifyManager: false,
      fromRemoteBaseline: remoteModelUpdate,
    );
    if (rootPermissionUpdate) {
      _reconcileProviderPermissionPolicy(
        configOptions: _state.configOptions,
        modeState: _state.modeState,
        previousModePolicy: previousModePolicy,
        isExplicitOrLiveChange:
            !_isActivelyLoadingSession && !notification.isReplay,
      );
      if (!_isActivelyLoadingSession && !notification.isReplay) {
        _confirmAntigravityRestriction();
      }
    }
  }

  /// Shown when the agent rewound to a point this device cannot find, so the
  /// chat still shows messages the agent no longer has.
  static const _rewoundOutOfSightNotice = AcpNoticeUpdate(
    title: 'Earlier messages were removed',
    description:
        'The agent went back to an earlier point in this chat. Reopen the '
        'chat to see where it continues from.',
    severity: 'warning',
  );

  /// Completes when the last rewind that [_askForRewoundRest] was for shows.
  Future<void>? _rewoundRest;

  /// Waits until no rewind is left to show. Another device can go back further
  /// while the host answers for one, which then never shows.
  Future<void> _rewoundRestShown() async {
    while (_rewoundRest != null) {
      await _rewoundRest;
    }
  }

  /// Whether the host has to say what a rewind to [cursorId] left: this copy
  /// does not know the place, or has nothing from before it.
  bool _asksForRewoundRest(String cursorId) =>
      attachment.sendsRewoundHistory &&
      _historyLoadDone == null &&
      _loadingTimelineBuilder == null &&
      !_timelineBuilder.isEmpty &&
      !_timelineBuilder.keepsSomeBefore(cursorId) &&
      (!_timelineBuilder.canPlaceCursor(cursorId) ||
          _state.earlierMessages != AcpEarlierMessages.none ||
          _timelineBuilder.snapshot().overflowed);

  /// Gets the end of the conversation as the rewind to [cursorId] left it. The
  /// chat shows what it had until that is here.
  void _askForRewoundRest(String cursorId) {
    final builder = _timelineBuilder;
    final placed = builder.canPlaceCursor(cursorId);
    final childrenHere = builder.childrenBefore(cursorId);
    final known = _childParents.keys.toSet();
    final firstOrder = builder.awaitRewound();
    final done = Completer<void>();
    final waiting = _rewoundRest = done.future;
    // A later rewind asks again, and a load brings the whole conversation.
    bool superseded() =>
        _disposed ||
        !identical(waiting, _rewoundRest) ||
        !identical(builder, _timelineBuilder) ||
        _loadingTimelineBuilder != null;
    unawaited(() async {
      AcpHistoryPage? rest;
      try {
        rest = await readAcpHistoryPage(
          await requestHistory({'op': 'page', 'rewound': cursorId})
              .timeout(_rewoundRestTimeout),
          sessionId: _key.acpSessionId,
          firstOrder: firstOrder,
        );
        if (rest.stale) rest = null;
      } on Object catch (error) {
        _diagnostics.warning(
          'acp.session',
          'rewound_rest_failed',
          fields: {'errorType': error.runtimeType},
        );
      }
      final shows = !superseded();
      // Before the chat changes, which saves it: one that waits is not saved.
      if (identical(waiting, _rewoundRest)) _rewoundRest = null;
      if (shows) {
        _takeRewoundRest(
          rest,
          placed: placed,
          children: rest?.children ?? childrenHere,
          // Without an answer, one whose start is no longer here counts as
          // left: it began before all that is.
          known: rest == null ? const {} : known,
        );
      }
      done.complete();
    }());
  }

  /// Shows [rest], what a rewind left, in place of what it removed. Without it
  /// the removed messages go if the place of the rewind was [placed] here, as
  /// then they are all there is.
  ///
  /// The subagents [children] are left. Of the others, those here or in [known]
  /// were removed, unless they started since.
  void _takeRewoundRest(
    AcpHistoryPage? rest, {
    required bool placed,
    required Set<String> children,
    required Set<String> known,
  }) {
    if (rest == null && !placed) {
      // The next attach opens the chat anew, or a load does.
      _noteHistoryGap();
      _diagnostics.warning('acp.session', 'rewind_not_placed');
      _update(
        (s) => s.copyWith(
          notices: _enqueueNotice(s.notices, _rewoundOutOfSightNotice),
        ),
      );
      return;
    }
    final before = _childrenInTimeline(_timelineBuilder).union(known);
    _latePictures.keepPicturesOf(_timelineBuilder.snapshot());
    _timelineBuilder.takeRewound(
      rest?.timeline ?? const AcpTimeline.empty(),
      children: children,
    );
    _latePictures.attached();
    final left = _childrenInTimeline(_timelineBuilder).union(children);
    _rewoundChildren.removeAll(left);
    final gone = _withDescendants(before.difference(left));
    if (gone.isNotEmpty) _rememberRewoundChildren(gone);
    final wholeConversation = rest != null && rest.first && rest.complete;
    _update(
      (s) => _withoutChildren(s, gone).copyWith(
        timeline: _timelineBuilder.snapshot(),
        earlierMessages: wholeConversation
            ? AcpEarlierMessages.none
            : AcpEarlierMessages.onHost,
        // Its place was among what is gone.
        clearHandoffContextResetAfterOrder: true,
      ),
    );
    _diagnostics.info(
      'acp.session',
      'rewound_rest_taken',
      fields: {
        'entries': rest?.timeline.length ?? 0,
        'wholeConversation': wholeConversation,
      },
    );
  }

  /// A prompt that replaces the removed ones waits this long at most.
  static const _rewoundRestTimeout = Duration(seconds: 10);

  static const _maxNotices = 5;
  static const _maxPromptSuggestions = 8;
  static const _maxHistoryLoadLateWrites = 1024;

  static List<AcpNoticeUpdate> _enqueueNotice(
    List<AcpNoticeUpdate> existing,
    AcpNoticeUpdate notice, {
    AcpNoticeUpdate? replacing,
  }) {
    final updated = <AcpNoticeUpdate>[
      for (final item in existing)
        if (replacing == null || !identical(item, replacing)) item,
      notice,
    ];
    return updated.length <= _maxNotices
        ? updated
        : updated.sublist(updated.length - _maxNotices);
  }

  static List<T> _bounded<T>(List<T> values, int maxLength) =>
      values.length <= maxLength
      ? values
      : values.sublist(values.length - maxLength);

  /// Mirrors the shared capability registry's pending requests that belong to
  /// this ACP session into UI-facing [AcpSessionState] snapshots.
  ///
  /// This is the single place pending permissions/writes are derived: the
  /// registry (owned by the bridge attachment's capability service) is the
  /// only live responder, so there is nothing left to deduplicate here beyond
  /// filtering by session id.
  void _onCapabilityRequestsChanged(
    List<cap.AcpPendingClientRequest> requests,
  ) {
    final permissions = <AcpPendingPermission>[];
    final writes = <AcpPendingWrite>[];
    final pendingPermissionKeys = <String>{};
    for (final request in requests) {
      if (!_showsRequestsFor(request.sessionId)) continue;
      switch (request) {
        case cap.AcpPendingPermission(:final permission):
          final toolCall = permission.toolCall;
          pendingPermissionKeys.add(request.id);
          // A request borrowed from a loading replacement is only shown: its
          // tool call belongs to that session's transcript, not this one.
          if (_ownsSession(request.sessionId)) {
            _mergePermissionToolCall(request.id, permission);
          }
          permissions.add(
            AcpPendingPermission(
              requestKey: request.decisionKey,
              sessionId: request.sessionId,
              toolCallId: acpScopedToolId(
                _childScope(request.sessionId),
                toolCall.toolCallId,
              ),
              options: permission.options,
              requestedAt: request.requestedAt,
              title: permission.title ?? toolCall.title,
              description: permission.description,
              toolKind: toolCall.toolKind,
              subject: acpToolCallSubject(toolCall),
              fullSubject: acpToolCallFullSubject(toolCall),
              isInteraction: isAcpInteractionPermissionRequest(permission),
            ),
          );
        case cap.AcpPendingFileWrite(:final path, :final content):
          writes.add(
            AcpPendingWrite(
              requestKey: request.decisionKey,
              sessionId: request.sessionId,
              path: path,
              contentByteLength: utf8.encode(content).length,
              requestedAt: request.requestedAt,
            ),
          );
        case cap.AcpPendingElicitation():
          // Mirrored by _elicitationsFor, which also keeps request-scoped ones.
          break;
      }
    }
    _mergedPermissionToolCalls.retainAll(pendingPermissionKeys);
    final pendingElicitations = _elicitationsFor(requests);
    final hasPendingCapabilityRequest =
        permissions.isNotEmpty ||
        writes.isNotEmpty ||
        pendingElicitations.isNotEmpty;
    if (_state.attached && _state.status == AcpConnectionStatus.ready) {
      _backgroundWork.setPendingCapabilityRequests(
        hasPending: hasPendingCapabilityRequest,
        promptOpen: _isPromptOpen,
      );
    }
    final hadCoalescedUpdates =
        hasPendingCapabilityRequest &&
        (_pendingSessionUpdates.isNotEmpty ||
            _sessionUpdateCoalesceTimer != null);
    if (hadCoalescedUpdates) {
      _applyReceivedSessionUpdates();
    }
    _update(
      (s) => s.copyWith(
        timeline: hadCoalescedUpdates ? _timelineBuilder.snapshot() : null,
        pendingPermissions: permissions,
        pendingWrites: writes,
        pendingElicitations: pendingElicitations,
        awaitingElicitations: _awaitingElicitationsFor(),
        backgroundWork: _effectiveBackgroundWork(),
      ),
    );
    if (_historyReplayPublicationHeld) _publishPendingRequestsDuringReplay();
  }

  /// Publishes this session's pending requests while its replayed history is
  /// still held. An agent may ask for input while it handles session/load,
  /// and the load cannot finish until the user answers, so the prompt cannot
  /// wait for the transcript. Only the request fields change; the transcript
  /// stays as last published until the replay completes.
  void _publishPendingRequestsDuringReplay() {
    if (_disposed || !_manager._controllers.containsValue(this)) return;
    _publishedState = publishedState.copyWith(
      pendingPermissions: _state.pendingPermissions,
      pendingWrites: _state.pendingWrites,
      pendingElicitations: _state.pendingElicitations,
      awaitingElicitations: _state.awaitingElicitations,
    );
    _manager._emit();
  }

  /// Publishes connection status changes while replayed history is still held.
  /// Leaving `reconnecting` hidden behind the held transcript would stop the
  /// UI, window switcher, and foreground lifecycle hook from nudging recovery.
  void _publishConnectionStatusDuringReplay() {
    if (_disposed || !_manager._controllers.containsValue(this)) return;
    _publishedState = publishedState.copyWith(
      status: _state.status,
      restoringSession: _restoringSession,
      attached: _state.attached,
      transportState: _state.transportState,
      error: _state.error,
      clearError: _state.error == null,
    );
    _manager._emit();
  }

  /// Upserts the tool call described by a permission request into the
  /// timeline, once per request.
  ///
  /// The request's `toolCall` is a `ToolCallUpdate`. Agents may send the
  /// title, diff, and locations only there, without an earlier `tool_call`,
  /// so without this the user would approve an action they cannot see. It is
  /// queued behind already-received session updates to keep their order.
  void _mergePermissionToolCall(
    String requestKey,
    AcpPermissionRequest permission,
  ) {
    if (permission.toolCall.toolCallId.isEmpty) return;
    // An interaction already carries its question on the prompt and reply.
    // During load, synthesizing a tool from it would look like replayed
    // history and displace the bridge transcript. Real tool updates still
    // arrive on the session stream.
    if (_loadingTimelineBuilder != null &&
        isAcpInteractionPermissionRequest(permission)) {
      return;
    }
    if (!_mergedPermissionToolCalls.add(requestKey)) return;
    _enqueueTimelineUpdate(
      AcpSessionNotification(
        sessionId: permission.sessionId,
        update: permission.toolCall,
      ),
    );
  }

  /// Elicitations this session shows: its own, plus request-scoped ones that
  /// belong to no session and so surface on every session of the attachment.
  List<AcpSessionElicitation> _elicitationsFor(
    List<cap.AcpPendingClientRequest> requests,
  ) => [
    for (final request in requests)
      if (request is cap.AcpPendingElicitation &&
          (request.isRequestScoped || _showsRequestsFor(request.sessionId)))
        AcpSessionElicitation(
          requestKey: request.decisionKey,
          request: request.elicitation,
          requestedAt: request.requestedAt,
        ),
  ];

  List<AcpAwaitingElicitation> _awaitingElicitationsFor() => [
    for (final awaiting
        in attachment.capabilityService?.registry.awaitingElicitations ??
            const <AcpAwaitingElicitation>[])
      if (awaiting.sessionId == null || _showsRequestsFor(awaiting.sessionId))
        awaiting,
  ];

  /// The request whose card the user decided on.
  ///
  /// [requestKey] names that one request. Since the card was drawn, another
  /// device may have answered the request and the agent used its ID again:
  /// the decision is not for the later request, and nothing is answered.
  static cap.AcpPendingClientRequest _decidedRequest(
    AcpClientCapabilityService service,
    String requestKey,
  ) =>
      service.registry.forDecision(requestKey) ??
      (throw StateError('No pending request for this decision'));

  Future<void> acceptElicitation(
    String requestKey,
    Map<String, Object?>? content,
  ) async {
    final service = attachment.capabilityService;
    if (service == null) return;
    final pending = _decidedRequest(service, requestKey);
    final owner = _responseOwner(pending.sessionId);
    final submitted = content == null ? null : AcpJson.immutableObject(content);
    await service.acceptElicitation(pending.id, content: submitted);
    if (pending
        case cap.AcpPendingElicitation(
          elicitation: final AcpFormElicitation form,
        )
        when submitted != null) {
      owner?._recordQuestionResponse(
        form.scope.sessionId,
        AcpElicitationQuestionnaire.of(form).answers(submitted),
        toolCallId: form.scope.toolCallId,
      );
    }
  }

  // Resolve before sending. In-place resume can retire this controller
  // while the answer is in flight. The loading chat already leases this
  // attachment even though it is not yet published in the manager.
  _SessionController? _responseOwner(String sessionId) {
    if (sessionId.isEmpty || _ownsSession(sessionId)) return this;
    if (sessionId != _replacementSessionId) return null;
    return attachment._openSessions.entries
        .firstWhereOrNull((entry) => entry.value == sessionId)
        ?.key;
  }

  void _recordQuestionResponse(
    String? sessionId,
    List<AcpQuestionAnswer> answers, {
    String? toolCallId,
    String? parentToolCallId,
  }) {
    if (_disposed ||
        answers.isEmpty ||
        (sessionId != null && !_ownsSession(sessionId))) {
      return;
    }
    final child = sessionId == null ? null : _childScope(sessionId);
    _applyReceivedSessionUpdates();
    final sentAt = _clock();
    void append(AcpTimelineBuilder timeline) => timeline.appendQuestionResponse(
      answers,
      sentAt: sentAt,
      childSessionId: child,
      toolCallId: toolCallId,
      parentToolCallId: parentToolCallId,
    );
    _historyLoadLateWrites?.add(append);
    append(_loadingTimelineBuilder ?? _timelineBuilder);
    _update(
      (s) => s.copyWith(
        lastActivityAt: sentAt,
        timeline: _timelineBuilder.snapshot(),
      ),
    );
  }

  Future<void> declineElicitation(String requestKey) async {
    final service = attachment.capabilityService;
    if (service == null) return;
    await service.declineElicitation(_decidedRequest(service, requestKey).id);
  }

  Future<void> cancelElicitation(String requestKey) async {
    final service = attachment.capabilityService;
    if (service == null) return;
    await service.cancelElicitation(_decidedRequest(service, requestKey).id);
  }

  void dismissAwaitingElicitation(String elicitationId) =>
      attachment.capabilityService?.dismissAwaitingElicitation(elicitationId);

  Future<void> respondToPermission(String requestKey, String optionId) async {
    final service = attachment.capabilityService;
    if (service == null) return;
    final pending = _decidedRequest(service, requestKey);
    final owner = _responseOwner(pending.sessionId);
    await service.selectPermission(pending.id, optionId);
    if (pending case cap.AcpPendingPermission(:final permission)
        when isAcpInteractionPermissionRequest(permission)) {
      final option = permission.options.firstWhere(
        (item) => item.id == optionId,
      );
      final tool = permission.toolCall;
      final question =
          [permission.title, tool.title, tool.reason, permission.description]
              .whereType<String>()
              .map((text) => text.trim())
              .firstWhereOrNull((text) => text.isNotEmpty);
      owner?._recordQuestionResponse(
        permission.sessionId,
        [
          (
            question: question ?? 'Choose an option',
            answer: option.name.isEmpty ? option.id : option.name,
            note: null,
          ),
        ],
        toolCallId: tool.toolCallId,
        parentToolCallId: acpMetaParentToolCallId(tool.meta),
      );
    }
    _diagnostics.debug(
      'acp.session',
      'permission_resolved',
      fields: {'outcome': 'selected'},
    );
    _manager._telemetry.permissionOutcome(outcome: 'selected');
  }

  Future<void> cancelPermission(String requestKey) async {
    final service = attachment.capabilityService;
    if (service == null) return;
    await service.cancelPermission(_decidedRequest(service, requestKey).id);
    _diagnostics.debug(
      'acp.session',
      'permission_resolved',
      fields: {'outcome': 'cancelled'},
    );
    _manager._telemetry.permissionOutcome(outcome: 'cancelled');
  }

  String? pendingWriteContent(String requestKey) {
    final pending = attachment.capabilityService?.registry.forDecision(
      requestKey,
    );
    return pending is cap.AcpPendingFileWrite ? pending.content : null;
  }

  Future<void> approveWrite(String requestKey) async {
    final service = attachment.capabilityService;
    if (service == null) return;
    await service.approveWrite(_decidedRequest(service, requestKey).id);
    _diagnostics.debug(
      'acp.session',
      'write_resolved',
      fields: {'outcome': 'approved'},
    );
    _manager._telemetry.permissionOutcome(outcome: 'write_approved');
  }

  Future<void> rejectWrite(String requestKey) async {
    final service = attachment.capabilityService;
    if (service == null) return;
    await service.rejectWrite(_decidedRequest(service, requestKey).id);
    _diagnostics.debug(
      'acp.session',
      'write_resolved',
      fields: {'outcome': 'rejected'},
    );
    _manager._telemetry.permissionOutcome(outcome: 'write_rejected');
  }

  void clearPendingHandoffContext() {
    if (_disposed || _state.pendingHandoffContext == null) return;
    _update((s) => s.copyWith(clearPendingHandoffContext: true));
    _shareWaitingPrompts();
  }

  Future<AcpPromptResult> prompt(
    List<AcpContentBlock> content, {
    void Function(String localMessageId)? onQueued,
  }) {
    if (_disposed || _replacementSessionId != null) {
      return Future<AcpPromptResult>.error(const AcpPromptNotSentException());
    }
    // A send that finished preparing after another device took the input
    // cannot be queued here: this read-only view never drains its queue.
    if (isHeldElsewhere) {
      return Future<AcpPromptResult>.error(
        const AcpInputHeldElsewhereException(
          delivery: AcpInputDelivery.notSent,
        ),
      );
    }
    final snapshot = List<AcpContentBlock>.unmodifiable(content);
    // Estimate from the block payloads; the JSON-RPC connection enforces the
    // exact frame size when it serialises the prompt once for the wire.
    final encodedBytes = snapshot.fold<int>(
      0,
      (total, block) => total + approximateContentBlockBytes(block),
    );
    final pendingCount =
        _promptQueue.length + (_promptActive || _detachedTurnInFlight ? 1 : 0);
    if (pendingCount >= acpPromptQueueMaxCount ||
        _queuedPromptBytes + encodedBytes > acpPromptQueueMaxBytes) {
      return Future<AcpPromptResult>.error(const AcpPromptQueueFullException());
    }

    // A prompt shows at once, with what has come before it.
    _endCatchUp();
    final localMessageId = _timelineBuilder.appendLocalUserPrompt(
      snapshot,
      queued: true,
    );
    final queued = _QueuedAcpPrompt(
      content: snapshot,
      localMessageId: localMessageId,
      idempotencyKey: _manager._idempotencyKeyFactory(),
      encodedBytes: encodedBytes,
    );
    _promptQueue.addLast(queued);
    _queuedPromptBytes += encodedBytes;
    _update(
      (s) => s.copyWith(
        clearLastStopReason: true,
        lastActivityAt: _clock(),
        timeline: _timelineBuilder.snapshot(),
        // The prompt makes them out of date; the agent sends a new list.
        promptSuggestions: const <AcpPromptSuggestion>[],
      ),
    );
    onQueued?.call(localMessageId);
    unawaited(_drainPromptQueue());
    return queued.completer.future;
  }

  bool cancelQueuedPrompt(String messageId) {
    if (_disposed || _state.steeringMessageId == messageId) {
      return false;
    }
    final queued = _promptQueue.firstWhereOrNull(
      (p) => p.localMessageId == messageId,
    );
    if (queued == null) return false;
    _promptQueue.remove(queued);
    _queuedPromptBytes -= queued.encodedBytes;
    if (queued.inBridgeQueue) {
      // Until the bridge has heard, its queue still lists the prompt.
      _sharedRemoved.add(queued.sharedId!);
      _queueOp('remove', queued);
    }
    final timeline = _timelineBuilder.removeLocalUserPrompt(messageId);
    _update(
      (s) => s.copyWith(
        timeline: timeline,
        clearEditingQueuedMessageId: s.editingQueuedMessageId == messageId,
      ),
    );
    if (!queued.completer.isCompleted) {
      queued.completer.completeError(const AcpQueuedPromptCancelledException());
    }
    unawaited(_drainPromptQueue());
    return true;
  }

  List<AcpContentBlock>? beginEditingQueuedPrompt(String messageId) {
    if (_disposed || _state.steeringMessageId == messageId) {
      return null;
    }
    final queued = _promptQueue.firstWhereOrNull(
      (p) => p.localMessageId == messageId,
    );
    // Another device's user has it open.
    if (queued == null || queued.heldElsewhere) return null;
    final previous = _state.editingQueuedMessageId;
    if (previous != messageId) {
      if (previous != null) _releaseSharedHold(previous);
      queued.holdRefused = false;
      // The bridge does not send a prompt while it is open in a composer.
      if (queued.inBridgeQueue) _queueOp('hold', queued);
      _update((s) => s.copyWith(editingQueuedMessageId: messageId));
      if (previous != null) {
        unawaited(_drainPromptQueue());
      }
    }
    return queued.content;
  }

  /// Lets the bridge send the prompt under [messageId] again, when it was
  /// holding it for an edit here.
  void _releaseSharedHold(String messageId) {
    final queued = _promptQueue.firstWhereOrNull(
      (p) => p.localMessageId == messageId,
    );
    if (queued != null && queued.inBridgeQueue) _queueOp('release', queued);
  }

  void endEditingQueuedPrompt(String messageId) {
    if (_disposed || _state.editingQueuedMessageId != messageId) {
      return;
    }
    _releaseSharedHold(messageId);
    _update((s) => s.copyWith(clearEditingQueuedMessageId: true));
    unawaited(_drainPromptQueue());
  }

  bool replaceQueuedPrompt(String messageId, List<AcpContentBlock> content) {
    if (_disposed || _state.steeringMessageId == messageId) {
      return false;
    }
    final existing = _promptQueue.firstWhereOrNull(
      (p) => p.localMessageId == messageId,
    );
    // Another device was editing it first, and this edit would undo that
    // one.
    if (existing == null || existing.holdRefused || existing.heldElsewhere) {
      return false;
    }

    final snapshot = List<AcpContentBlock>.unmodifiable(content);
    final encodedBytes = snapshot.fold<int>(
      0,
      (total, block) => total + approximateContentBlockBytes(block),
    );
    final nextQueuedBytes =
        _queuedPromptBytes - existing.encodedBytes + encodedBytes;
    if (nextQueuedBytes > acpPromptQueueMaxBytes) {
      throw const AcpPromptQueueFullException();
    }

    existing
      ..content = snapshot
      ..idempotencyKey = _manager._idempotencyKeyFactory()
      ..encodedBytes = encodedBytes;
    _queuedPromptBytes = nextQueuedBytes;
    if (existing.inBridgeQueue) {
      // This also ends the bridge's hold on it.
      existing.replacing = true;
      _queueOp(
        'replace',
        existing,
        extra: {
          'prompt': [for (final block in snapshot) block.toJson()],
        },
      );
    }

    final timeline = _timelineBuilder.replaceQueuedUserPrompt(
      messageId,
      snapshot,
    );
    _update(
      (s) => s.copyWith(
        timeline: timeline,
        lastActivityAt: _clock(),
        clearEditingQueuedMessageId: s.editingQueuedMessageId == messageId,
      ),
    );
    unawaited(_drainPromptQueue());
    return true;
  }

  Future<AcpSteeringOutcome?> steerQueuedPrompt(
    String messageId, {
    int? expectedTurnToken,
  }) async {
    if (_disposed ||
        !_state.canSteerQueuedPrompt ||
        _state.pendingHandoffContext != null ||
        _handoffDeliveryInFlight ||
        (expectedTurnToken != null &&
            _state.activeTurnToken != expectedTurnToken) ||
        _state.editingQueuedMessageId == messageId ||
        !_holdsAttachment ||
        _historyReplayPublicationHeld ||
        _replacementSessionId != null) {
      return null;
    }
    final queued = _promptQueue.firstWhereOrNull(
      (p) => p.localMessageId == messageId,
    );
    if (queued == null) return null; // A stale tap after normal dispatch.
    // Another device's user has it open, or the bridge is being asked for
    // another prompt to steer with.
    if (queued.heldElsewhere || _takingForSteer) return null;
    final steerAttachment = attachment;
    final sessionId = _key.acpSessionId;
    final viaExtension =
        steerAttachment.initialization?.supportsSteering ?? false;
    final viaV2 = !viaExtension && steerAttachment.client.isV2;
    final viaConcurrentV1 =
        !viaExtension &&
        !viaV2 &&
        _supportsConcurrentV1PromptSteer(
          providerId: _key.providerId,
          agentInfo: steerAttachment.initialization?.agentInfo,
        );
    if (queued.inBridgeQueue && (viaExtension || viaV2 || viaConcurrentV1)) {
      // The bridge would send it as well once the turn ended, so it comes
      // out of the bridge's queue first. An interruption needs no such care:
      // the bridge sends the prompt, moved to the front, when the turn it
      // interrupts has ended.
      final taken = Completer<bool>();
      _takingForSteer = true;
      try {
        _queueOp('take', queued, taken: taken);
        if (!await taken.future) return null;
      } finally {
        _takingForSteer = false;
      }
      if (_disposed ||
          !_state.canSteerQueuedPrompt ||
          _state.pendingHandoffContext != null ||
          _handoffDeliveryInFlight ||
          (expectedTurnToken != null &&
              _state.activeTurnToken != expectedTurnToken) ||
          _state.editingQueuedMessageId == messageId ||
          !_holdsAttachment ||
          !identical(attachment, steerAttachment) ||
          _historyReplayPublicationHeld ||
          _replacementSessionId != null ||
          !_promptQueue.contains(queued)) {
        // The turn moved on while the bridge answered: the prompt waits
        // again.
        unawaited(_drainPromptQueue());
        return null;
      }
    }
    if (viaExtension) {
      return _steerViaExtension(
        queued,
        steerAttachment: steerAttachment,
        sessionId: sessionId,
        expectedTurnToken: expectedTurnToken,
      );
    }
    if (viaV2) {
      return _steerViaV2Prompt(
        queued,
        steerAttachment: steerAttachment,
        sessionId: sessionId,
      );
    }
    if (viaConcurrentV1) {
      return _steerViaConcurrentV1Prompt(
        queued,
        steerAttachment: steerAttachment,
        sessionId: sessionId,
      );
    }
    return _interruptAndSteerQueuedPrompt(
      queued,
      steerAttachment: steerAttachment,
      sessionId: sessionId,
      expectedTurnToken: expectedTurnToken,
    );
  }

  Future<AcpSteeringOutcome?> _steerViaConcurrentV1Prompt(
    _QueuedAcpPrompt queued, {
    required _BridgeAttachment steerAttachment,
    required String sessionId,
  }) async {
    if (_isAcpAntigravityProvider(
          providerId: _key.providerId,
          agentInfo: steerAttachment.initialization?.agentInfo,
        ) &&
        (_state.pendingPermissions.isNotEmpty ||
            _state.pendingElicitations.isNotEmpty)) {
      return AcpSteeringOutcome.declined;
    }
    var turn = _concurrentV1Turn;
    Completer<void>? detachedDrainDone;
    if (turn == null ||
        !identical(turn.attachment, steerAttachment) ||
        turn.sessionId != sessionId ||
        turn.allSettled.isCompleted) {
      if (!_detachedTurnInFlight || _promptActive) {
        return AcpSteeringOutcome.declined;
      }
      turn = _ConcurrentV1Turn(
        attachment: steerAttachment,
        sessionId: sessionId,
        detachedOrigin: true,
      );
      detachedDrainDone = Completer<void>();
      _concurrentV1Turn = turn;
      _promptActive = true;
      _promptDrainDone = detachedDrainDone;
    }
    final seq = turn.register();
    if (detachedDrainDone != null) {
      unawaited(_finishDetachedConcurrentV1Turn(turn, detachedDrainDone));
    }

    final messageId = queued.localMessageId;
    _applyReceivedSessionUpdates();
    _timelineBuilder.expectSteerEcho(messageId, queued.content);
    // Reserve the user message's position before writing so reply chunks that
    // arrive before onSent cannot appear above it.
    final dispatchedTimeline = _timelineBuilder.markLocalUserPromptSent(
      messageId,
    );
    _update(
      (s) => s.copyWith(
        steeringMessageId: messageId,
        timeline: dispatchedTimeline,
      ),
    );
    final outputAtDispatch = _rootOutputRevision;
    var sent = false;
    Object? requestId;
    int? outputAtError;
    final dispatched = Completer<bool>();

    final rpcFuture = steerAttachment.client.prompt(
      sessionId: sessionId,
      content: queued.content,
      onRequestId: (id) => requestId = id,
      maySendAgain: () => _maySendAgain(queued),
      onSent: () {
        sent = true;
        _hadPromptSubmission = true;
        if (_promptQueue.remove(queued)) {
          _queuedPromptBytes -= queued.encodedBytes;
        }
        _activePrompt = queued;
        if (!_disposed) {
          _update(
            (s) => s.copyWith(
              clearSteeringMessageId: true,
              lastActivityAt: _clock(),
            ),
          );
        }
        if (!dispatched.isCompleted) {
          dispatched.complete(true);
        }
      },
      onErrorReceived: (_) {
        outputAtError ??= _rootOutputRevision;
      },
    );

    unawaited(
      _awaitConcurrentV1Steer(
        rpcFuture,
        turn: turn,
        seq: seq,
        queued: queued,
        steerAttachment: steerAttachment,
        outputAtDispatch: outputAtDispatch,
        getOutputAtError: () => outputAtError,
        wasSent: () => sent,
        getRequestId: () => requestId,
        dispatched: dispatched,
      ),
    );
    final wasDispatched = await dispatched.future;
    if (wasDispatched) {
      return AcpSteeringOutcome.injected;
    }
    return _promptQueue.contains(queued) ? AcpSteeringOutcome.declined : null;
  }

  Future<void> _awaitConcurrentV1Steer(
    Future<AcpPromptResult> rpcFuture, {
    required _ConcurrentV1Turn turn,
    required int seq,
    required _QueuedAcpPrompt queued,
    required _BridgeAttachment steerAttachment,
    required int outputAtDispatch,
    required int? Function() getOutputAtError,
    required bool Function() wasSent,
    required Object? Function() getRequestId,
    required Completer<bool> dispatched,
  }) async {
    final messageId = queued.localMessageId;
    try {
      final result = await rpcFuture;
      if (!dispatched.isCompleted) {
        if (_promptQueue.remove(queued)) {
          _queuedPromptBytes -= queued.encodedBytes;
        }
        if (!_disposed) {
          _update(
            (s) => s.copyWith(
              clearSteeringMessageId: true,
              lastActivityAt: _clock(),
            ),
          );
        }
        dispatched.complete(true);
      }
      turn.recordResult(seq, result);
      if (turn.finish(seq) && !turn.detachedOrigin) {
        _finalizeConcurrentV1Turn(turn, steerAttachment);
      }
      if (!queued.completer.isCompleted) {
        queued.completer.complete(result);
      }
    } on Object catch (error, stackTrace) {
      if (!wasSent()) {
        if (turn.finish(seq) && !turn.detachedOrigin) {
          _finalizeConcurrentV1Turn(turn, steerAttachment);
        }
        _timelineBuilder.forgetSteerEcho(messageId);
        AcpTimeline? timeline;
        if (!_promptQueue.contains(queued)) {
          if (!queued.completer.isCompleted) {
            queued.completer.completeError(
              isHeldElsewhere
                  ? const AcpInputHeldElsewhereException(
                      delivery: AcpInputDelivery.notSent,
                    )
                  : const AcpPromptNotSentException(),
              stackTrace,
            );
          }
          timeline = _timelineBuilder.removeLocalUserPrompt(messageId);
        } else {
          timeline = _timelineBuilder.restoreQueuedUserPrompt(
            messageId,
            queueOrder: [for (final item in _promptQueue) item.localMessageId],
          );
        }
        if (!_disposed) {
          _update(
            (s) => s.copyWith(clearSteeringMessageId: true, timeline: timeline),
          );
        }
        if (!dispatched.isCompleted) {
          dispatched.complete(false);
        }
        return;
      }
      _handlePromptError(
        queued,
        steerAttachment,
        error,
        stackTrace,
        sent: !_neverArrived(error),
        outputAtDispatch: outputAtDispatch,
        outputAtError: getOutputAtError(),
        requestId: getRequestId(),
        turn: turn,
        seq: seq,
      );
    }
  }

  /// Whether a break in the network took a request before the agent got it.
  static bool _neverArrived(Object error) =>
      error is AcpRequestLostException && !error.maybeDelivered;

  /// Whether [queued], which a break in the network took before the agent got
  /// it, may go out now. The user may have stopped it since, or have given up
  /// on it and typed the same again.
  bool _maySendAgain(_QueuedAcpPrompt queued) =>
      !_disposed &&
      _state.promptStatus != AcpPromptStatus.cancelling &&
      !_queuedAgain(queued);

  bool _queuedAgain(_QueuedAcpPrompt queued) {
    String encode(_QueuedAcpPrompt prompt) =>
        jsonEncode([for (final block in prompt.content) block.toJson()]);
    return _promptQueue.any(
      (later) =>
          !identical(later, queued) &&
          later.encodedBytes == queued.encodedBytes &&
          encode(later) == encode(queued),
    );
  }

  void _handlePromptError(
    _QueuedAcpPrompt queued,
    _BridgeAttachment promptAttachment,
    Object error,
    StackTrace stackTrace, {
    required bool sent,
    required int outputAtDispatch,
    int? outputAtError,
    Object? requestId,
    _ConcurrentV1Turn? turn,
    int seq = 0,
    _TurnModelChange? modelChange,
  }) {
    if (error is AcpRemoteException &&
        AcpCopilotEventBridge.isDeadSessionError(error)) {
      promptAttachment.markTerminated();
    }
    final detached =
        !identical(attachment, promptAttachment) ||
        !_holdsAttachment ||
        !_state.attached ||
        _state.status == AcpConnectionStatus.detached;
    // A request that never started writing was not in flight.
    final detachedInFlight = sent && detached;
    if (detachedInFlight) {
      _diagnostics.info(
        'acp.session',
        'prompt_detached_in_flight',
        fields: {'queuedPromptCount': _promptQueue.length},
      );
    }
    // Another device took the input. That is no failure of this view,
    // whether or not the prompt started writing.
    if (detached && isHeldElsewhere) {
      if (turn != null && turn.finish(seq) && !turn.detachedOrigin) {
        _finalizeConcurrentV1Turn(turn, promptAttachment);
      }
      _completeHeldElsewherePrompt(
        queued,
        promptAttachment,
        neverSent: !sent,
        requestId: requestId,
      );
      return;
    }
    if (detachedInFlight) {
      if (turn != null && turn.finish(seq) && !turn.detachedOrigin) {
        _finalizeConcurrentV1Turn(turn, promptAttachment);
      }
      if (!queued.completer.isCompleted) {
        queued.completer.completeError(error, stackTrace);
      }
      return;
    }
    if (error is AcpRequestCancelledException) {
      // The prompt reached the agent and its turn was cancelled: end it
      // like a `cancelled` stop instead of rolling back as a failure.
      const result = AcpPromptResult(stopReason: AcpStopReason.cancelled);
      if (turn != null) {
        turn.recordResult(seq, result);
        if (turn.finish(seq) && !turn.detachedOrigin) {
          _finalizeConcurrentV1Turn(turn, promptAttachment);
        }
      } else {
        final endedTimeline = _endPromptTurn();
        _update(
          (s) => s.copyWith(
            backgroundWork: _effectiveBackgroundWork(),
            timeline: endedTimeline,
            promptStatus: AcpPromptStatus.idle,
            lastStopReason: result.stopReason,
            lastActivityAt: _clock(),
          ),
        );
      }
      if (!queued.completer.isCompleted) {
        queued.completer.complete(result);
      }
      return;
    }
    // Once the agent may have acted on the prompt it stays in the transcript
    // above that output; only confirmed pre-admission rejections roll back.
    _applyReceivedSessionUpdates();
    final isConcurrentSteer = turn != null && (seq > 1 || turn.detachedOrigin);
    final preAdmission =
        !sent ||
        (error is AcpRemoteException &&
            ((outputAtError ?? _rootOutputRevision) == outputAtDispatch ||
                (isConcurrentSteer &&
                    (error.code == -32600 ||
                        error.code == -32601 ||
                        error.code == -32602))));
    final midTurn = sent && error is AcpRemoteException && !preAdmission;
    final rollbackModel =
        !midTurn &&
        modelChange != null &&
        (turn == null || !turn.hasOlderInFlight(seq));
    if (rollbackModel) modelChange.removeMarkers(_timelineBuilder);
    final rolledBackTimeline = midTurn
        ? _timelineBuilder.snapshot()
        : _timelineBuilder.removeLocalUserPrompt(queued.localMessageId);
    final mapped = _mapPromptError(error);
    // Typed again since: that copy goes out, so this one is not handed back.
    final sentTwice = _neverArrived(error) && _queuedAgain(queued);
    // Nothing the user has to be told: they stopped it or sent it again, or
    // the chat already says why it is closed.
    final silent =
        _neverArrived(error) &&
        (sentTwice ||
            detached ||
            _state.promptStatus == AcpPromptStatus.cancelling);
    if (turn != null) {
      final olderStillInFlight = turn.hasOlderInFlight(seq);
      final recordTurnError =
          !silent &&
          (!preAdmission ||
              (!olderStillInFlight &&
                  !turn.detachedOrigin &&
                  !turn.hasOutcome));
      if (recordTurnError) {
        turn.recordError(seq, mapped);
      }
      if (!_disposed) {
        _update(
          (s) => s.copyWith(
            status: mapped.kind.requiresAuthentication
                ? AcpConnectionStatus.authenticationRequired
                : s.status,
            pendingAuthentication: mapped.kind.requiresAuthentication,
            error: recordTurnError ? mapped : null,
            activeModel: rollbackModel ? modelChange.previousModel : null,
            clearActiveModel:
                rollbackModel && modelChange.previousModel == null,
            timeline: rolledBackTimeline,
          ),
          syncActiveModel: !rollbackModel,
        );
      }
      if (turn.finish(seq) && !turn.detachedOrigin) {
        _finalizeConcurrentV1Turn(turn, promptAttachment);
      }
    } else {
      _backgroundWork.endAgentTurn();
      _update(
        (s) => s.copyWith(
          backgroundWork: _effectiveBackgroundWork(),
          status: mapped.kind.requiresAuthentication
              ? AcpConnectionStatus.authenticationRequired
              : s.status,
          pendingAuthentication: mapped.kind.requiresAuthentication,
          promptStatus: AcpPromptStatus.idle,
          activeModel: rollbackModel ? modelChange.previousModel : null,
          clearActiveModel: rollbackModel && modelChange.previousModel == null,
          error: silent ? null : mapped,
          timeline: rolledBackTimeline,
        ),
        syncActiveModel: !rollbackModel,
      );
    }
    if (!queued.completer.isCompleted) {
      queued.completer.completeError(
        sentTwice
            ? const AcpQueuedPromptCancelledException()
            : !sent
            ? const AcpPromptNotSentException()
            : midTurn
            ? AcpPromptFailedMidTurnException(error)
            : error,
        stackTrace,
      );
    }
  }

  void _finalizeConcurrentV1Turn(
    _ConcurrentV1Turn turn,
    _BridgeAttachment promptAttachment,
  ) {
    if (turn.finalized) return;
    final detached =
        !identical(attachment, promptAttachment) ||
        !_holdsAttachment ||
        !_state.attached ||
        _state.status == AcpConnectionStatus.detached;
    if (_disposed || detached || _detachedTurnInFlight) {
      return;
    }
    turn.finalized = true;
    if (identical(_concurrentV1Turn, turn)) {
      _concurrentV1Turn = null;
    }
    if (turn.finalResult case final result?) {
      final endedTimeline = _endPromptTurn();
      _update(
        (s) => s.copyWith(
          backgroundWork: _effectiveBackgroundWork(),
          timeline: endedTimeline,
          promptStatus: AcpPromptStatus.idle,
          lastStopReason: result.stopReason,
          lastTurnUsage: result.usage,
          clearLastTurnUsage: result.usage == null,
          clearError: turn.hadError,
          lastActivityAt: _clock(),
        ),
      );
    } else if (turn.lastError case final mapped?) {
      _backgroundWork.endAgentTurn();
      _update(
        (s) => s.copyWith(
          backgroundWork: _effectiveBackgroundWork(),
          status: mapped.kind.requiresAuthentication
              ? AcpConnectionStatus.authenticationRequired
              : s.status,
          pendingAuthentication: mapped.kind.requiresAuthentication,
          promptStatus: AcpPromptStatus.idle,
          error: mapped,
        ),
      );
    } else {
      _backgroundWork.endAgentTurn();
      _update(
        (s) => s.copyWith(
          backgroundWork: _effectiveBackgroundWork(),
          promptStatus: AcpPromptStatus.idle,
          lastActivityAt: _clock(),
        ),
      );
    }
  }

  Future<void> _finishDetachedConcurrentV1Turn(
    _ConcurrentV1Turn turn,
    Completer<void> drainDone,
  ) async {
    try {
      if (_detachedTurnInFlight && !_disposed) {
        final idle = _detachedTurnIdleCompleter ??= Completer<void>();
        await idle.future;
      }
      turn.markRemoteIdle();
      await turn.allSettled.future;
      if (_detachedTurnRefreshesSetup) {
        await _refreshDetachedSetupIfPending(turn.attachment);
      }
      _finalizeConcurrentV1Turn(turn, turn.attachment);
    } finally {
      if (identical(_concurrentV1Turn, turn)) {
        _concurrentV1Turn = null;
      }
      if (identical(_promptDrainDone, drainDone)) {
        _activePrompt = null;
        _promptActive = false;
        _promptDrainDone = null;
      }
      if (!drainDone.isCompleted) {
        drainDone.complete();
      }
      _scheduleRecentPersistence();
      if (!_disposed && !_detachedTurnInFlight) {
        unawaited(_drainPromptQueue());
      }
      unawaited(_followCrossedRemotePrompt());
    }
  }

  Future<AcpSteeringOutcome?> _steerViaExtension(
    _QueuedAcpPrompt queued, {
    required _BridgeAttachment steerAttachment,
    required String sessionId,
    required int? expectedTurnToken,
  }) async {
    final messageId = queued.localMessageId;
    final active = _activePrompt;
    _applyReceivedSessionUpdates();
    _timelineBuilder.expectSteerEcho(messageId, queued.content);
    _update((s) => s.copyWith(steeringMessageId: messageId));
    var sent = false;
    var fallbackToInterrupt = false;
    var handedOffToInterrupt = false;
    AcpSteeringOutcome? outcome = AcpSteeringOutcome.declined;
    try {
      try {
        final result = await steerAttachment.client.steer(
          sessionId: sessionId,
          content: queued.content,
          maySendAgain: () => _maySendAgain(queued),
          onSent: () => sent = true,
        );
        outcome = result.outcome;
        if (result.unsupported) {
          fallbackToInterrupt = true;
        } else if (outcome == AcpSteeringOutcome.injected) {
          if (active != null) {
            queued.completer.complete(
              active.completer.future.onError<AcpRemoteException>(
                (error, stack) => Error.throwWithStackTrace(
                  AcpPromptFailedMidTurnException(error),
                  stack,
                ),
              ),
            );
          } else {
            // A reattached turn has no local prompt response to observe.
            queued.completer.complete(
              const AcpPromptResult(stopReason: AcpStopReason('unknown')),
            );
          }
        }
      } on Object catch (error, stack) {
        if (error is AcpRemoteException && error.code == -32601) {
          fallbackToInterrupt = true;
          outcome = AcpSteeringOutcome.declined;
        } else if (!sent ||
            _neverArrived(error) ||
            (error is AcpRemoteException &&
                error is! AcpRequestCancelledException)) {
          outcome = AcpSteeringOutcome.declined;
        } else {
          // Delivery is ambiguous. The composer offers explicit recovery rather
          // than having the queue automatically send the same content again.
          outcome = null;
          queued.completer.completeError(error, stack);
        }
      }
      if (fallbackToInterrupt &&
          !_disposed &&
          _state.pendingHandoffContext == null &&
          !_handoffDeliveryInFlight &&
          (_promptActive || _detachedTurnInFlight) &&
          _promptQueue.contains(queued) &&
          identical(attachment, steerAttachment) &&
          _key.acpSessionId == sessionId &&
          _holdsAttachment &&
          !_historyReplayPublicationHeld &&
          _replacementSessionId == null &&
          _state.editingQueuedMessageId != messageId &&
          (expectedTurnToken == null ||
              _state.activeTurnToken == expectedTurnToken)) {
        _timelineBuilder.forgetSteerEcho(messageId);
        final restored = _timelineBuilder.restoreQueuedUserPrompt(
          messageId,
          queueOrder: [for (final item in _promptQueue) item.localMessageId],
        );
        if (restored != null) {
          _update((s) => s.copyWith(timeline: restored));
        }
        handedOffToInterrupt = true;
        return await _interruptAndSteerQueuedPrompt(
          queued,
          steerAttachment: steerAttachment,
          sessionId: sessionId,
          expectedTurnToken: expectedTurnToken,
          alreadyHoldingSteeringLock: true,
        );
      }
      return outcome;
    } finally {
      if (!handedOffToInterrupt) {
        AcpTimeline? timeline;
        if (outcome != AcpSteeringOutcome.declined) {
          if (_promptQueue.remove(queued)) {
            _queuedPromptBytes -= queued.encodedBytes;
          }
          _applyReceivedSessionUpdates();
          timeline = outcome == AcpSteeringOutcome.injected
              ? _timelineBuilder.markLocalUserPromptSent(messageId)
              : _timelineBuilder.removeLocalUserPrompt(messageId);
        } else {
          _timelineBuilder.forgetSteerEcho(messageId);
          if (!_promptQueue.contains(queued)) {
            // Close or writer takeover already returned the rest of the queue.
            if (!queued.completer.isCompleted) {
              queued.completer.completeError(
                isHeldElsewhere
                    ? const AcpInputHeldElsewhereException(
                        delivery: AcpInputDelivery.notSent,
                      )
                    : const AcpPromptNotSentException(),
              );
            }
            timeline = _timelineBuilder.removeLocalUserPrompt(messageId);
          } else {
            timeline = _timelineBuilder.restoreQueuedUserPrompt(
              messageId,
              queueOrder: [
                for (final item in _promptQueue) item.localMessageId,
              ],
            );
          }
        }
        if (!_disposed) {
          _update(
            (s) => s.copyWith(clearSteeringMessageId: true, timeline: timeline),
          );
          unawaited(_drainPromptQueue());
        }
      }
    }
  }

  Future<AcpSteeringOutcome?> _steerViaV2Prompt(
    _QueuedAcpPrompt queued, {
    required _BridgeAttachment steerAttachment,
    required String sessionId,
  }) async {
    final messageId = queued.localMessageId;
    final active = _activePrompt;
    final activeV2Turn = _pendingV2Turn;
    _applyReceivedSessionUpdates();
    final ignoredPriorEchoes = [
      for (final pending in _timelineBuilder.pendingPromptEchoesMatching(
        queued.content,
      ))
        () {
          final authoritativeRemoteId = _remoteIdForLocalUserPrompt(
            pending.localMessageId,
          );
          final hasPendingRemoteId =
              pending.remoteMessageId != null &&
              pending.remoteMessageId!.isNotEmpty &&
              pending.remoteMessageId != pending.localMessageId;
          final preExistingRemoteId = hasPendingRemoteId
              ? pending.remoteMessageId
              : authoritativeRemoteId;
          final isAuthoritative = hasPendingRemoteId
              ? (pending.remoteMessageIdAuthoritative ||
                    authoritativeRemoteId == pending.remoteMessageId)
              : authoritativeRemoteId != null;
          return _V2SteerChunkEcho(
            queued.content,
            localMessageId: pending.localMessageId,
            index: pending.index,
            textOffset: pending.textOffset,
            remoteId: preExistingRemoteId,
            remoteIdAuthoritative: isAuthoritative,
            fromAmbiguousOther: pending.fromAmbiguousOther,
          );
        }(),
    ];
    final knownPriorRemoteMessageIds = <String>[
      if (active != null) ?_remoteIdForLocalUserPrompt(active.localMessageId),
    ];
    final steerTurn = _PendingV2Turn(
      attachment: steerAttachment,
      // When an owned Turn 1 is active, _pendingV2Turn absorbs Turn 1's idle.
      // For an active detached turn (no _pendingV2Turn and no idle observed
      // yet), the first idle may belong to that detached turn rather than a
      // newly started Turn 2.
      wasForegroundActiveAtDispatch:
          activeV2Turn == null &&
          _detachedTurnInFlight &&
          !_detachedTurnObservedIdle,
      priorV2Turn: activeV2Turn,
      priorLocalMessageId: active?.localMessageId,
      steerLocalMessageId: messageId,
      steerContent: queued.content,
      ignoredPriorEchoes: ignoredPriorEchoes,
      knownPriorRemoteMessageIds: knownPriorRemoteMessageIds,
    );
    _pendingV2SteerTurn = steerTurn;
    _timelineBuilder.expectSteerEcho(messageId, queued.content);
    _update((s) => s.copyWith(steeringMessageId: messageId));
    var sent = false;
    AcpSteeringOutcome? outcome = AcpSteeringOutcome.declined;
    String? remoteMessageId;
    _PendingV2Turn? adoptedTurn;
    AcpPromptResult? adoptedSyncResult;
    try {
      final ackOrResult = await steerAttachment.client.prompt(
        sessionId: sessionId,
        content: queued.content,
        idempotencyKey: queued.idempotencyKey,
        onRequestId: (id) => steerTurn.requestId = id,
        maySendAgain: () => _maySendAgain(queued),
        onSent: () {
          sent = true;
          _hadPromptSubmission = true;
          steerTurn.sent = true;
        },
        onResponseReceived: (result) {
          AcpTimeline? reconciledTimeline;
          if (sessionId == _key.acpSessionId) {
            if (result.messageId case final remoteId?
                when remoteId.isNotEmpty) {
              reconciledTimeline = _timelineBuilder
                  .correlatePromptRemoteMessageId(messageId, remoteId);
              steerTurn.bindSteerRemoteMessageId(remoteId);
            }
          }
          if (result.isAsyncAck && !steerTurn.consumedByPriorTurn) {
            if (_isPriorTurnActiveForSteer(steerTurn)) {
              steerTurn.markConsumedBySteerAck();
            } else {
              steerTurn.inserted = true;
              if (steerTurn.bufferedFastIdleOutcome case final fastOutcome?) {
                steerTurn.settle(fastOutcome);
              }
            }
          }
          if (reconciledTimeline != null && !_disposed) {
            _update((s) => s.copyWith(timeline: reconciledTimeline));
          }
        },
        onErrorReceived: (error) {
          if (identical(_pendingV2SteerTurn, steerTurn)) {
            _pendingV2SteerTurn = null;
          }
          steerTurn.settle(_V2TurnOutcome.error(error));
        },
      );
      remoteMessageId = ackOrResult.messageId;
      outcome = AcpSteeringOutcome.injected;
      final turn1ConsumedSteer =
          steerTurn.consumedByPriorTurn ||
          _isPriorTurnActiveForSteer(steerTurn);
      if (turn1ConsumedSteer) {
        if (active != null) {
          queued.completer.complete(
            active.completer.future.onError<AcpRemoteException>(
              (error, stack) => Error.throwWithStackTrace(
                AcpPromptFailedMidTurnException(error),
                stack,
              ),
            ),
          );
        } else {
          // A reattached turn has no local prompt response to observe.
          queued.completer.complete(
            const AcpPromptResult(stopReason: AcpStopReason('unknown')),
          );
        }
      } else if (ackOrResult.isAsyncAck) {
        // Turn 1 finished while this v2 prompt was in flight, so the agent
        // started a new turn for it. Adopt that turn until it goes idle.
        adoptedTurn = steerTurn;
      } else {
        adoptedSyncResult = ackOrResult;
      }
      if ((adoptedTurn != null || adoptedSyncResult != null) &&
          _promptActive &&
          (activeV2Turn == null ||
              activeV2Turn.completer.isCompleted ||
              activeV2Turn.bufferedFastIdleOutcome != null)) {
        // Turn 1 already finished (either settled its v2 completer or buffered
        // its fast idle awaiting Turn 1's own acknowledgement). Wait for
        // _drainPromptQueue to exit while steeringMessageId and
        // _pendingV2SteerTurn stay held so no queued prompt can preempt Turn 2
        // and Turn 2 stays tracked through handoff.
        await _promptDrainDone?.future;
      }
      return outcome;
    } on Object catch (error, stack) {
      if (!sent ||
          _neverArrived(error) ||
          (error is AcpRemoteException &&
              error is! AcpRequestCancelledException)) {
        return AcpSteeringOutcome.declined;
      }
      // In ACP v2, -32800 on session/prompt means cancellation before
      // insertion; report cancelled rather than ambiguous delivery so the
      // composer offers cancelled recovery without auto-resending.
      outcome = null;
      if (error is AcpRequestCancelledException) {
        if (!queued.completer.isCompleted) {
          queued.completer.complete(
            const AcpPromptResult(stopReason: AcpStopReason.cancelled),
          );
        }
      } else if (!queued.completer.isCompleted) {
        queued.completer.completeError(error, stack);
      }
      return null;
    } finally {
      if (identical(_pendingV2SteerTurn, steerTurn)) {
        _pendingV2SteerTurn = null;
      }
      AcpTimeline? timeline;
      if (outcome != AcpSteeringOutcome.declined) {
        if (_promptQueue.remove(queued)) {
          _queuedPromptBytes -= queued.encodedBytes;
        }
        _applyReceivedSessionUpdates();
        timeline = outcome == AcpSteeringOutcome.injected
            ? _timelineBuilder.markLocalUserPromptSent(messageId)
            : _timelineBuilder.removeLocalUserPrompt(messageId);
      } else {
        _timelineBuilder.forgetSteerEcho(messageId);
        if (!_promptQueue.contains(queued)) {
          if (!queued.completer.isCompleted) {
            queued.completer.completeError(
              isHeldElsewhere
                  ? const AcpInputHeldElsewhereException(
                      delivery: AcpInputDelivery.notSent,
                    )
                  : const AcpPromptNotSentException(),
            );
          }
          timeline = _timelineBuilder.removeLocalUserPrompt(messageId);
        } else {
          timeline = _timelineBuilder.restoreQueuedUserPrompt(
            messageId,
            queueOrder: [for (final item in _promptQueue) item.localMessageId],
          );
        }
      }
      if (_disposed) {
        if (!queued.completer.isCompleted) {
          if (adoptedSyncResult case final syncResult?) {
            queued.completer.complete(syncResult);
          } else if (adoptedTurn != null) {
            queued.completer.completeError(
              const AcpConnectionClosedException(),
            );
          }
        }
      } else {
        if (outcome == AcpSteeringOutcome.injected &&
            remoteMessageId != null &&
            remoteMessageId.isNotEmpty) {
          _correlateUserPromptMessageId(
            sessionId: sessionId,
            localMessageId: messageId,
            remoteMessageId: remoteMessageId,
          );
          timeline = _timelineBuilder.snapshot();
        }
        if (adoptedSyncResult case final syncResult?) {
          if (_detachedTurnInFlight &&
              (steerTurn.sawPriorForegroundIdle || _detachedTurnObservedIdle)) {
            _stopDetachedTurnMonitor(keepPendingSetupRefresh: true);
          }
          final endedTimeline = _endPromptTurn();
          _update(
            (s) => s.copyWith(
              clearSteeringMessageId: true,
              backgroundWork: _effectiveBackgroundWork(),
              timeline: endedTimeline,
              promptStatus: AcpPromptStatus.idle,
              lastStopReason: syncResult.stopReason,
              lastTurnUsage: syncResult.usage,
              clearLastTurnUsage: syncResult.usage == null,
              lastActivityAt: _clock(),
            ),
          );
          if (!queued.completer.isCompleted) {
            queued.completer.complete(syncResult);
          }
          if (_detachedTurnRefreshesSetup) {
            unawaited(
              _refreshDetachedSetupIfPending(steerAttachment)
                  .whenComplete(_drainPromptQueue),
            );
          } else {
            unawaited(_drainPromptQueue());
          }
        } else if (adoptedTurn != null &&
            !_promptActive &&
            (!_detachedTurnInFlight ||
                adoptedTurn.sawPriorForegroundIdle ||
                _detachedTurnObservedIdle) &&
            identical(attachment, steerAttachment) &&
            _holdsAttachment &&
            _state.attached) {
          if (_detachedTurnInFlight) {
            _stopDetachedTurnMonitor(keepPendingSetupRefresh: true);
          }
          _adoptV2SteerTurn(
            queued,
            adoptedTurn,
            promptAttachment: steerAttachment,
            timeline: timeline,
          );
        } else {
          if (adoptedTurn != null && !queued.completer.isCompleted) {
            queued.completer.complete(
              const AcpPromptResult(stopReason: AcpStopReason('unknown')),
            );
          }
          _update(
            (s) => s.copyWith(clearSteeringMessageId: true, timeline: timeline),
          );
          unawaited(_drainPromptQueue());
        }
      }
    }
  }

  void _adoptV2SteerTurn(
    _QueuedAcpPrompt queued,
    _PendingV2Turn v2Turn, {
    required _BridgeAttachment promptAttachment,
    required AcpTimeline? timeline,
  }) {
    _promptActive = true;
    final drainDone = Completer<void>();
    _promptDrainDone = drainDone;
    _activePrompt = queued;
    final turnToken = ++_activeTurnToken;
    // Adopt a fresh completion tracker so repeated steer adoptions do not
    // retain an unbounded chain of completed predecessors or echo matchers.
    final adopted =
        _PendingV2Turn(
            attachment: promptAttachment,
            wasForegroundActiveAtDispatch: false,
          )
          ..sent = true
          ..inserted = true;
    final existingOutcome =
        v2Turn.settledOutcome ?? v2Turn.bufferedFastIdleOutcome;
    if (existingOutcome != null) {
      adopted.settle(existingOutcome);
    } else {
      _pendingV2Turn = adopted;
    }
    if (_backgroundWork.endAgentTurn()) {
      _unpromptedTurnGeneration++;
    }
    _update(
      (s) => s.copyWith(
        clearSteeringMessageId: true,
        backgroundWork: _effectiveBackgroundWork(),
        promptStatus: AcpPromptStatus.streaming,
        activeTurnToken: turnToken,
        clearLastStopReason: true,
        clearError: true,
        lastActivityAt: _clock(),
        timeline: timeline,
      ),
    );
    unawaited(
      _finishAdoptedV2Turn(
        queued,
        adopted,
        promptAttachment: promptAttachment,
        drainDone: drainDone,
      ),
    );
  }

  Future<void> _finishAdoptedV2Turn(
    _QueuedAcpPrompt queued,
    _PendingV2Turn v2Turn, {
    required _BridgeAttachment promptAttachment,
    required Completer<void> drainDone,
  }) async {
    try {
      final outcome = await v2Turn.completer.future;
      if (outcome.error case final turnError?) {
        Error.throwWithStackTrace(turnError, StackTrace.current);
      }
      final result = outcome.result!;
      await _refreshDetachedSetupIfPending(promptAttachment);
      if (_disposed ||
          !identical(attachment, promptAttachment) ||
          !_holdsAttachment ||
          !_state.attached ||
          _state.status == AcpConnectionStatus.detached) {
        if (!queued.completer.isCompleted) {
          queued.completer.complete(result);
        }
        return;
      }
      final endedTimeline = _endPromptTurn();
      _update(
        (s) => s.copyWith(
          backgroundWork: _effectiveBackgroundWork(),
          timeline: endedTimeline,
          promptStatus: AcpPromptStatus.idle,
          lastStopReason: result.stopReason,
          lastTurnUsage: result.usage,
          clearLastTurnUsage: result.usage == null,
          lastActivityAt: _clock(),
        ),
      );
      if (!queued.completer.isCompleted) {
        queued.completer.complete(result);
      }
    } on Object catch (error, stackTrace) {
      if (identical(_pendingV2Turn, v2Turn)) {
        _pendingV2Turn = null;
      }
      if (error is AcpRemoteException &&
          AcpCopilotEventBridge.isDeadSessionError(error)) {
        promptAttachment.markTerminated();
      }
      final detached =
          !identical(attachment, promptAttachment) ||
          !_holdsAttachment ||
          !_state.attached ||
          _state.status == AcpConnectionStatus.detached;
      if (detached && isHeldElsewhere) {
        _completeHeldElsewherePrompt(queued, promptAttachment);
        return;
      }
      if (detached) {
        if (!queued.completer.isCompleted) {
          queued.completer.completeError(error, stackTrace);
        }
        return;
      }
      if (error is AcpRequestCancelledException) {
        const result = AcpPromptResult(stopReason: AcpStopReason.cancelled);
        await _refreshDetachedSetupIfPending(promptAttachment);
        if (_disposed ||
            !identical(attachment, promptAttachment) ||
            !_holdsAttachment ||
            !_state.attached ||
            _state.status == AcpConnectionStatus.detached) {
          if (!queued.completer.isCompleted) {
            queued.completer.complete(result);
          }
          return;
        }
        final endedTimeline = _endPromptTurn();
        _update(
          (s) => s.copyWith(
            backgroundWork: _effectiveBackgroundWork(),
            timeline: endedTimeline,
            promptStatus: AcpPromptStatus.idle,
            lastStopReason: result.stopReason,
            lastActivityAt: _clock(),
          ),
        );
        if (!queued.completer.isCompleted) {
          queued.completer.complete(result);
        }
        return;
      }
      _applyReceivedSessionUpdates();
      final mapped = _mapPromptError(error);
      _backgroundWork.endAgentTurn();
      _update(
        (s) => s.copyWith(
          backgroundWork: _effectiveBackgroundWork(),
          status: mapped.kind.requiresAuthentication
              ? AcpConnectionStatus.authenticationRequired
              : s.status,
          pendingAuthentication: mapped.kind.requiresAuthentication,
          promptStatus: AcpPromptStatus.idle,
          error: mapped,
          timeline: _timelineBuilder.snapshot(),
        ),
      );
      if (!queued.completer.isCompleted) {
        queued.completer.completeError(
          error is AcpRemoteException
              ? AcpPromptFailedMidTurnException(error)
              : error,
          stackTrace,
        );
      }
    } finally {
      if (identical(_activePrompt, queued)) {
        _activePrompt = null;
      }
      _promptActive = false;
      if (identical(_promptDrainDone, drainDone)) {
        _promptDrainDone = null;
      }
      if (!drainDone.isCompleted) {
        drainDone.complete();
      }
      _scheduleRecentPersistence();
      if (!_disposed) {
        unawaited(_drainPromptQueue());
      }
      unawaited(_followCrossedRemotePrompt());
    }
  }

  Future<AcpSteeringOutcome?> _interruptAndSteerQueuedPrompt(
    _QueuedAcpPrompt queued, {
    required _BridgeAttachment steerAttachment,
    required String sessionId,
    required int? expectedTurnToken,
    bool alreadyHoldingSteeringLock = false,
  }) async {
    final messageId = queued.localMessageId;
    if (_disposed ||
        !identical(attachment, steerAttachment) ||
        _key.acpSessionId != sessionId ||
        !_holdsAttachment ||
        _historyReplayPublicationHeld ||
        _replacementSessionId != null ||
        _state.editingQueuedMessageId == messageId ||
        (expectedTurnToken != null &&
            _state.activeTurnToken != expectedTurnToken) ||
        !_promptQueue.contains(queued)) {
      if (alreadyHoldingSteeringLock) {
        AcpTimeline? timeline;
        if (!_promptQueue.contains(queued)) {
          if (!queued.completer.isCompleted) {
            queued.completer.completeError(
              isHeldElsewhere
                  ? const AcpInputHeldElsewhereException(
                      delivery: AcpInputDelivery.notSent,
                    )
                  : const AcpPromptNotSentException(),
            );
          }
          timeline = _timelineBuilder.removeLocalUserPrompt(messageId);
        }
        if (!_disposed) {
          _update(
            (s) => s.copyWith(clearSteeringMessageId: true, timeline: timeline),
          );
          unawaited(_drainPromptQueue());
        }
      }
      return null;
    }
    if (!_promptActive && !_detachedTurnInFlight) {
      if (alreadyHoldingSteeringLock && !_disposed) {
        _update((s) => s.copyWith(clearSteeringMessageId: true));
        unawaited(_drainPromptQueue());
      }
      return AcpSteeringOutcome.declined;
    }
    final previousStatus = _state.promptStatus;
    _update(
      (s) => s.copyWith(
        steeringMessageId: messageId,
        promptStatus: AcpPromptStatus.cancelling,
      ),
    );
    var cancelled = false;
    try {
      if (_usesSharedQueue) {
        // The bridge sends it next. It hears so before it hears the turn
        // was cancelled, so it sends nothing else first.
        if (queued.inBridgeQueue) {
          _queueOp('promote', queued);
        } else if (queued.home == _QueueHome.taken) {
          _addToSharedQueue(queued, first: true);
        }
      }
      await steerAttachment.client.cancel(sessionId);
      cancelled = true;
      return AcpSteeringOutcome.interrupted;
    } on Object {
      return AcpSteeringOutcome.declined;
    } finally {
      AcpTimeline? timeline;
      if (!_promptQueue.contains(queued)) {
        // Close or writer takeover cleared the queue while cancel was awaited.
        if (!queued.completer.isCompleted) {
          queued.completer.completeError(
            isHeldElsewhere
                ? const AcpInputHeldElsewhereException(
                    delivery: AcpInputDelivery.notSent,
                  )
                : const AcpPromptNotSentException(),
          );
        }
        timeline = _timelineBuilder.removeLocalUserPrompt(messageId);
      } else if (cancelled) {
        _promptQueue
          ..remove(queued)
          ..addFirst(queued);
        timeline = _timelineBuilder.promoteQueuedUserPrompt(messageId);
      }
      if (!_disposed) {
        final restoreStatus =
            !cancelled && _state.promptStatus == AcpPromptStatus.cancelling
            ? previousStatus
            : null;
        _update(
          (s) => s.copyWith(
            clearSteeringMessageId: true,
            promptStatus: restoreStatus,
            timeline: timeline,
          ),
        );
        unawaited(_drainPromptQueue());
      }
    }
  }

  /// Applies the turn's output, then closes its reply: anything the agent
  /// sends after the response is a turn it started on its own.
  AcpTimeline _endPromptTurn() {
    _applyReceivedSessionUpdates();
    if (_backgroundWork.endAgentTurn()) {
      _unpromptedTurnGeneration++;
    }
    return _timelineBuilder.closeOpenMessage();
  }

  /// Whether this device sends the first queued prompt itself. With a bridge
  /// that keeps the queue that is only a prompt the bridge does not have.
  bool get _firstQueuedPromptIsOwn =>
      !_usesSharedQueue || !_promptQueue.first.inBridgeQueue;

  // Codex handles its built-ins locally or starts a special turn for them.
  // They must stay at the front of the prompt, even before the adapter has
  // published its command list.
  static const _codexCommands = {
    'compact',
    'goal',
    'logout',
    'mcp',
    'plan',
    'rename',
    'review',
    'review-branch',
    'review-commit',
    'skills',
    'status',
  };

  bool _acceptsHandoffContext(String? command) {
    if (command == null) return true;
    if (_key.providerId != AcpBuiltinProviderIds.codex ||
        kAcpHandoffFreshSlashCommands.contains(command) ||
        _codexCommands.contains(command)) {
      return false;
    }
    // codex-acp forwards /$skill and unrecognized names such as /doit as
    // ordinary prompts. Skills also appear in the advertised command list.
    return command.startsWith(r'$') ||
        !_state.availableCommands.any((c) => c.name.toLowerCase() == command);
  }

  Future<void> _drainPromptQueue() async {
    _shareWaitingPrompts();
    // A new session takes prompts only once session/new has named it and any
    // active session/load RPC has settled.
    if (_key.acpSessionId.isEmpty ||
        _dispatchHolds > 0 ||
        _promptActive ||
        _detachedTurnInFlight ||
        // Another device's prompt may have a turn in flight.
        _remotePromptCrossedOwnTurn ||
        _crossedRemotePromptChecks > 0 ||
        _disposed ||
        _historyReplayPublicationHeld ||
        _isActivelyLoadingSession ||
        _state.status != AcpConnectionStatus.ready) {
      return;
    }
    if (_historyGapOpen) {
      _fillHistoryGap();
      return;
    }
    _promptActive = true;
    final drainDone = Completer<void>();
    _promptDrainDone = drainDone;
    try {
      while (_promptQueue.isNotEmpty &&
          _firstQueuedPromptIsOwn &&
          _dispatchHolds == 0 &&
          _state.steeringMessageId == null &&
          _promptQueue.first.localMessageId != _state.editingQueuedMessageId &&
          !_disposed &&
          !_detachedTurnInFlight &&
          !_remotePromptCrossedOwnTurn &&
          !_historyGapOpen &&
          !_historyReplayPublicationHeld &&
          !_isActivelyLoadingSession &&
          _state.status == AcpConnectionStatus.ready &&
          _holdsAttachment &&
          _state.attached) {
        final queued = _promptQueue.removeFirst();
        _activePrompt = queued;
        _writingOwnPrompt = true;
        final turnToken = ++_activeTurnToken;
        _queuedPromptBytes -= queued.encodedBytes;
        _applyReceivedSessionUpdates();
        final turnModelChange = _beginTurnModel(recordChange: true);
        final pendingHandoff = _state.pendingHandoffContext;
        final slashCommand = acpLeadingSlashCommand(queued.content);
        final isFreshResetCommand =
            slashCommand != null &&
            kAcpHandoffFreshSlashCommands.contains(slashCommand);
        final clearsHandoff = pendingHandoff != null && isFreshResetCommand;
        final appliedHandoff =
            pendingHandoff != null && _acceptsHandoffContext(slashCommand)
            ? pendingHandoff
            : null;
        final dispatchContent = appliedHandoff == null
            ? queued.content
            : List<AcpContentBlock>.unmodifiable(<AcpContentBlock>[
                AcpTextContent(appliedHandoff.note),
                ...queued.content,
              ]);
        final dispatchedTimeline = _timelineBuilder
            .markLocalUserPromptDispatched(
              queued.localMessageId,
              dispatchContent,
            );
        final outputAtDispatch = _rootOutputRevision;
        final wasForegroundActiveAtDispatch =
            _liveRootExecutionState == AcpSessionExecutionState.running ||
            _liveRootExecutionState ==
                AcpSessionExecutionState.requiresAction ||
            _backgroundWork.state.agentTurn;
        if (_backgroundWork.endAgentTurn()) {
          _unpromptedTurnGeneration++;
        }
        _update(
          (s) => s.copyWith(
            backgroundWork: _effectiveBackgroundWork(),
            activeModel: turnModelChange.activeModel,
            promptStatus: AcpPromptStatus.streaming,
            activeTurnToken: turnToken,
            clearLastStopReason: true,
            clearPendingHandoffContext: appliedHandoff != null || clearsHandoff,
            clearError: true,
            lastActivityAt: _clock(),
            timeline: dispatchedTimeline,
          ),
        );
        final promptAttachment = attachment;
        final trackingHandoffDelivery = appliedHandoff != null || clearsHandoff;
        if (trackingHandoffDelivery) {
          _handoffDeliveryInFlight = true;
        }
        var sent = false;
        Object? requestId;
        int? outputAtError;
        final v2Turn = promptAttachment.client.isV2
            ? _PendingV2Turn(
                attachment: promptAttachment,
                wasForegroundActiveAtDispatch: wasForegroundActiveAtDispatch,
              )
            : null;
        if (v2Turn != null) {
          _pendingV2Turn = v2Turn;
        }
        final v1Turn =
            !promptAttachment.client.isV2 &&
                _supportsConcurrentV1PromptSteer(
                  providerId: _key.providerId,
                  agentInfo: promptAttachment.initialization?.agentInfo,
                )
            ? _ConcurrentV1Turn(
                attachment: promptAttachment,
                sessionId: _key.acpSessionId,
              )
            : null;
        final v1Seq = v1Turn?.register() ?? 0;
        if (v1Turn != null) {
          _concurrentV1Turn = v1Turn;
        }
        try {
          final ackOrResult = await promptAttachment.client.prompt(
            sessionId: _key.acpSessionId,
            content: dispatchContent,
            idempotencyKey: promptAttachment.client.isV2
                ? queued.idempotencyKey
                : null,
            onRequestId: (id) {
              requestId = id;
              v2Turn?.requestId = id;
            },
            maySendAgain: () => _maySendAgain(queued),
            onSent: () {
              sent = true;
              _hadPromptSubmission = true;
              v2Turn?.sent = true;
              // The bridge has this prompt before it hears of the ones
              // that wait behind it, so it sends none of them first.
              _writingOwnPrompt = false;
              _shareWaitingPrompts();
            },
            onResponseReceived: (result) {
              if (trackingHandoffDelivery &&
                  _handoffDeliveryInFlight &&
                  !result.isAsyncAck) {
                _handoffDeliveryInFlight = false;
                _shareWaitingPrompts();
              }
              if (v2Turn != null) {
                if (result.isAsyncAck) {
                  v2Turn.inserted = true;
                  if (v2Turn.bufferedFastIdleOutcome case final fastOutcome?) {
                    if (identical(_pendingV2Turn, v2Turn)) {
                      _pendingV2Turn = null;
                    }
                    v2Turn.settle(fastOutcome);
                  }
                } else {
                  if (identical(_pendingV2Turn, v2Turn)) {
                    _pendingV2Turn = null;
                  }
                  v2Turn.settle(_V2TurnOutcome.result(result));
                }
              }
              if (result.messageId case final remoteId?
                  when remoteId.isNotEmpty) {
                final reconciledTimeline = _timelineBuilder
                    .correlatePromptRemoteMessageId(
                      queued.localMessageId,
                      remoteId,
                    );
                final pendingSteer = _pendingV2SteerTurn;
                if (pendingSteer != null &&
                    queued.localMessageId != pendingSteer.steerLocalMessageId) {
                  pendingSteer.bindPriorRemoteMessageId(
                    queued.localMessageId,
                    remoteId,
                  );
                }
                if (reconciledTimeline != null && !_disposed) {
                  _update((s) => s.copyWith(timeline: reconciledTimeline));
                }
              }
            },
            onErrorReceived: (error) {
              outputAtError ??= _rootOutputRevision;
              if (v2Turn != null) {
                if (identical(_pendingV2Turn, v2Turn)) {
                  _pendingV2Turn = null;
                }
                v2Turn.settle(_V2TurnOutcome.error(error));
              }
            },
          );
          if (ackOrResult.messageId case final remoteMessageId?
              when remoteMessageId.isNotEmpty) {
            _correlateUserPromptMessageId(
              sessionId: _key.acpSessionId,
              localMessageId: queued.localMessageId,
              remoteMessageId: remoteMessageId,
            );
          }
          final AcpPromptResult result;
          if (ackOrResult.isAsyncAck && v2Turn != null) {
            v2Turn.inserted = true;
            if (v2Turn.bufferedFastIdleOutcome case final fastOutcome?) {
              if (identical(_pendingV2Turn, v2Turn)) {
                _pendingV2Turn = null;
              }
              v2Turn.settle(fastOutcome);
            }
            final outcome = await v2Turn.completer.future;
            if (outcome.error case final turnError?) {
              Error.throwWithStackTrace(turnError, StackTrace.current);
            }
            result = outcome.result!;
          } else {
            if (identical(_pendingV2Turn, v2Turn)) {
              _pendingV2Turn = null;
            }
            result = ackOrResult;
          }
          if (trackingHandoffDelivery && _handoffDeliveryInFlight) {
            _handoffDeliveryInFlight = false;
            _shareWaitingPrompts();
          }
          if (v1Turn != null) {
            v1Turn.recordResult(v1Seq, result);
            if (isFreshResetCommand &&
                result.stopReason != AcpStopReason.cancelled &&
                !_disposed) {
              final resetAfterOrder = _timelineBuilder
                  .snapshot()
                  .entries
                  .lastOrNull
                  ?.order;
              _update(
                (s) => s.copyWith(
                  handoffContextResetAfterOrder: resetAfterOrder,
                  plan: const <AcpPlanEntry>[],
                ),
              );
            }
            if (v1Turn.finish(v1Seq)) {
              _finalizeConcurrentV1Turn(v1Turn, promptAttachment);
            }
            if (!queued.completer.isCompleted) {
              queued.completer.complete(result);
            }
          } else {
            final endedTimeline = _endPromptTurn();
            final resetSucceeded =
                isFreshResetCommand &&
                result.stopReason != AcpStopReason.cancelled;
            final resetAfterOrder = resetSucceeded
                ? endedTimeline.entries.lastOrNull?.order
                : null;
            _update(
              (s) => s.copyWith(
                backgroundWork: _effectiveBackgroundWork(),
                timeline: endedTimeline,
                promptStatus: AcpPromptStatus.idle,
                lastStopReason: result.stopReason,
                lastTurnUsage: result.usage,
                clearLastTurnUsage: result.usage == null,
                handoffContextResetAfterOrder: resetAfterOrder,
                plan: resetSucceeded ? const <AcpPlanEntry>[] : null,
                lastActivityAt: _clock(),
              ),
            );
            if (!queued.completer.isCompleted) {
              queued.completer.complete(result);
            }
          }
        } on Object catch (error, stackTrace) {
          if (_neverArrived(error)) sent = false;
          _writingOwnPrompt = false;
          if (identical(_pendingV2Turn, v2Turn)) {
            _pendingV2Turn = null;
          }
          // In v2 a peer can cancel before it inserts the prompt. Drop the
          // optimistic copy in that case so only the retry carries the note.
          // A cancelled v1 turn keeps its prompt, even with no output.
          final peerCancelled =
              error is AcpRequestCancelledException && !error.cancelledLocally;
          final cancelledBeforeInsertion =
              peerCancelled && v2Turn != null && !v2Turn.inserted;
          final noOutput =
              (outputAtError ?? _rootOutputRevision) == outputAtDispatch;
          if (trackingHandoffDelivery &&
              (!sent ||
                  cancelledBeforeInsertion ||
                  (noOutput && (!peerCancelled || clearsHandoff))) &&
              !_disposed &&
              _state.pendingHandoffContext == null) {
            _update(
              (s) => s.copyWith(
                pendingHandoffContext: pendingHandoff,
                timeline: cancelledBeforeInsertion
                    ? _timelineBuilder.removeLocalUserPrompt(
                        queued.localMessageId,
                      )
                    : null,
              ),
            );
          }
          if (trackingHandoffDelivery && _handoffDeliveryInFlight) {
            _handoffDeliveryInFlight = false;
            _shareWaitingPrompts();
          }
          _handlePromptError(
            queued,
            promptAttachment,
            error,
            stackTrace,
            sent: sent,
            outputAtDispatch: outputAtDispatch,
            outputAtError: outputAtError,
            requestId: requestId,
            turn: v1Turn,
            seq: v1Seq,
            modelChange: turnModelChange,
          );
        }
        if (v1Turn != null) {
          await v1Turn.allSettled.future;
        }
      }
    } finally {
      _concurrentV1Turn = null;
      _activePrompt = null;
      _writingOwnPrompt = false;
      _promptActive = false;
      if (identical(_promptDrainDone, drainDone)) {
        _promptDrainDone = null;
      }
      if (!drainDone.isCompleted) {
        drainDone.complete();
      }
      _scheduleRecentPersistence();
      unawaited(_followCrossedRemotePrompt());
    }
  }

  Future<void> cancelPrompt() async {
    final unpromptedAgentTurn =
        !_promptActive &&
        !_detachedTurnInFlight &&
        _state.promptStatus == AcpPromptStatus.idle;
    if (unpromptedAgentTurn) {
      final cancelAttachment = attachment;
      final sessionId = _key.acpSessionId;
      final hadAgentTurn = _backgroundWork.state.agentTurn;
      final turnGeneration = _unpromptedTurnGeneration;
      await cancelAttachment.client.cancel(sessionId);
      // Bind local foreground cleanup strictly to the attachment and unprompted
      // turn that were active when cancel was issued. Never blindly cancel
      // unrelated capability requests owned by independent background work or
      // requests that arrived while `session/cancel` was awaited.
      if (_disposed ||
          !identical(attachment, cancelAttachment) ||
          _key.acpSessionId != sessionId ||
          _promptActive ||
          _detachedTurnInFlight ||
          _state.promptStatus != AcpPromptStatus.idle ||
          _unpromptedTurnGeneration != turnGeneration) {
        return;
      }
      if (hadAgentTurn && _backgroundWork.endAgentTurn()) {
        _unpromptedTurnGeneration++;
        _update((s) => s.copyWith(backgroundWork: _effectiveBackgroundWork()));
      }
      return;
    }
    _update((s) => s.copyWith(promptStatus: AcpPromptStatus.cancelling));
    await attachment.client.cancel(_key.acpSessionId);
  }

  ({String sessionId, String rawId}) _unwrapScopedEntityId(
    String scopedId,
    String prefix,
  ) {
    final header = '$prefix\u0000';
    if (!scopedId.startsWith(header)) {
      return (sessionId: _key.acpSessionId, rawId: scopedId);
    }
    final rest = scopedId.substring(header.length);
    final colon = rest.indexOf(':');
    if (colon <= 0) {
      return (sessionId: _key.acpSessionId, rawId: scopedId);
    }
    final length = int.tryParse(rest.substring(0, colon));
    if (length == null || length <= 0 || colon + 1 + length > rest.length) {
      return (sessionId: _key.acpSessionId, rawId: scopedId);
    }
    final childId = rest.substring(colon + 1, colon + 1 + length);
    final rawId = rest.substring(colon + 1 + length);
    if (!_ownsSession(childId) || rawId.isEmpty) {
      return (sessionId: _key.acpSessionId, rawId: scopedId);
    }
    return (sessionId: childId, rawId: rawId);
  }

  Future<void> cancelToolCall(String toolCallId) async {
    if (!attachment.client.isV2) {
      throw const AcpUnsupportedCapabilityException('tool_call/cancel');
    }
    final resolved = _unwrapScopedEntityId(toolCallId, 'tool');
    await attachment.client.cancelToolCall(
      sessionId: resolved.sessionId,
      toolCallId: resolved.rawId,
    );
  }

  Future<void> cancelTerminal(String terminalId) async {
    if (!attachment.client.isV2) {
      throw const AcpUnsupportedCapabilityException('terminal/cancel');
    }
    final resolved = _unwrapScopedEntityId(terminalId, 'term');
    await attachment.client.cancelTerminal(
      sessionId: resolved.sessionId,
      terminalId: resolved.rawId,
    );
  }

  /// Sends `session/cancel` for one working child that advertises `cancel`.
  /// The child stays marked stopping until it reports that its work stopped.
  Future<void> cancelSubagent(String child) async {
    final activity = _state.childStates[child];
    if (activity == null ||
        !activity.canCancel ||
        activity.stopping ||
        !_isChildWorking(activity.status) ||
        !_childParents.containsKey(child)) {
      return;
    }
    void mark({required bool stopping}) => _update((s) {
      final current = s.childStates[child];
      if (current == null) return s;
      return s.copyWith(
        childStates: {
          ...s.childStates,
          child: (
            status: current.status,
            title: current.title,
            description: current.description,
            canCancel: current.canCancel,
            stopping: stopping && _isChildWorking(current.status),
          ),
        },
      );
    });
    mark(stopping: true);
    try {
      await attachment.client.cancel(child);
    } on Object {
      mark(stopping: false);
      rethrow;
    }
    // Cancelling a session's work answers its pending decisions.
    attachment.client.cancelBufferedSessionRequests(
      child,
      through: attachment.client.receivedRequestCount,
    );
    unawaited(attachment.capabilityService?.cancelSessionRequests(child));
  }

  static AcpSelectConfigOption? _modeOption(AcpSessionState state) => state
      .configOptions
      .whereType<AcpSelectConfigOption>()
      .where((option) => option.id == 'mode')
      .firstOrNull;

  String? get _currentAntigravityMode =>
      _modeOption(_state)?.currentValue ?? _state.modeState?.currentModeId;

  String? get _antigravityRestartMode =>
      _key.providerId == AcpBuiltinProviderIds.antigravity
      ? _restartModeFor(_state) ?? 'default'
      : null;

  static String? _restartModeFor(AcpSessionState? state) {
    if (state == null ||
        state.key.providerId != AcpBuiltinProviderIds.antigravity) {
      return null;
    }
    final mode =
        _modeOption(state)?.currentValue ?? state.modeState?.currentModeId;
    return _confirmedRestartMode(mode, state.permissionPolicy);
  }

  static String? _confirmedRestartMode(
    String? mode,
    AcpPermissionPolicy? policy,
  ) {
    // Older clients saved a local grant without switching Antigravity out
    // of Default. A local copy and the corresponding bridge snapshot must
    // both request Accept edits and wait for provider confirmation.
    if ((mode == 'default' || mode == null) &&
        policy == AcpPermissionPolicy.autoAcceptEdits) {
      return 'accept-edits';
    }
    if (mode == 'default' || mode == 'plan') return mode;
    return policy == AcpPermissionPolicy.autoAcceptEdits &&
            (mode == 'auto' || mode == 'accept-edits')
        ? mode
        : null;
  }

  // An Ask chosen during an outstanding Accept edits request must see
  // the acknowledged mode before deciding whether to send a downgrade.
  final _permissionChanges = SerialTaskQueue();

  Future<void> _changePermissions(Future<void> Function() change) {
    if (_key.providerId != AcpBuiltinProviderIds.antigravity) return change();
    return _permissionChanges.run(() async {
      if (_disposed || !_holdsAttachment) {
        throw const AcpConnectionClosedException();
      }
      await change();
    });
  }

  Future<void> _restoreAntigravityMode({String? restartMode}) async {
    if (_permissionPolicy != AcpPermissionPolicy.autoAcceptEdits &&
        _permissionPolicy != AcpPermissionPolicy.ask) {
      return;
    }
    try {
      await _applyAntigravityMode(restartMode: restartMode, remember: false);
    } on AcpRemoteException {
      // A host can stop supporting Auto, e.g. after an account change.
      // Keep the conversation and the mode the agent reported.
      _diagnostics.warning('acp.permissions', 'mode_restore_refused');
    } on AcpRequestTimeoutException {
      _diagnostics.warning('acp.permissions', 'mode_restore_timeout');
    }
  }

  // Auto also reviews safe commands. Never lose that choice when enabling
  // local edit approvals, or promote an edits-only choice to Auto.
  Future<void> _applyAntigravityMode({
    required bool remember,
    String? restartMode,
  }) async {
    if (_key.providerId != AcpBuiltinProviderIds.antigravity ||
        _disposed ||
        !_holdsAttachment) {
      return;
    }
    final option = _modeOption(_state);
    final modes = _state.modeState;
    final current = option?.currentValue ?? modes?.currentModeId;
    if (current != 'default' &&
        (restartMode == null ||
            (current != 'auto' && current != 'accept-edits'))) {
      return;
    }
    final mode = restartMode ?? 'accept-edits';
    if (mode == current) return;
    if (option != null) {
      if (!option.offers(mode)) return;
      await setConfigOption(
        configId: option.id,
        value: mode,
        remember: remember,
        fromUserAction: false,
      );
    } else {
      if (modes == null || !modes.availableModes.any((m) => m.id == mode)) {
        return;
      }
      await setMode(mode, remember: remember, fromUserAction: false);
    }
  }

  Future<void> setPermissionPolicy(
    AcpPermissionPolicy policy, {
    bool remember = true,
  }) async {
    final alreadyAligned =
        _permissionPolicy == policy &&
        !(policy == AcpPermissionPolicy.autoAcceptEdits &&
            _key.providerId == AcpBuiltinProviderIds.antigravity &&
            _currentAntigravityMode == 'default') &&
        _effectivePermissionPolicy.index <= policy.index &&
        (policy != AcpPermissionPolicy.readOnly ||
            !_hasUnreconciledReadOnlyControls());
    if (alreadyAligned) return;
    if (policy == AcpPermissionPolicy.autoAcceptEdits &&
        _key.providerId == AcpBuiltinProviderIds.antigravity &&
        _currentAntigravityMode == 'default') {
      // Restrict YOLO immediately. An upgrade from Ask must wait for
      // provider confirmation before granting any local or bridge access.
      if (_permissionPolicy == AcpPermissionPolicy.yolo) {
        await setPermissionPolicy(AcpPermissionPolicy.ask, remember: false);
      }
      await _applyAntigravityMode(remember: remember);
      if (_disposed || !_holdsAttachment) {
        throw const AcpConnectionClosedException();
      }
      if (_currentAntigravityMode != 'accept-edits') {
        throw StateError('Antigravity did not confirm Accept edits.');
      }
    }
    _permissionPolicy = policy;
    _syncPermissionPolicies();
    _update((state) => state.copyWith(permissionPolicy: policy));
    // Synchronize the requested restriction to the bridge immediately before
    // awaiting provider RPCs so the bridge never retains YOLO while downgrade
    // RPCs are in flight.
    unawaited(_configureHandoff(policyOverride: policy));
    if (_holdsAttachment && !_disposed && _key.acpSessionId.isNotEmpty) {
      if (policy == AcpPermissionPolicy.readOnly) {
        final enforced = await _enforceReadOnlyProviderControls();
        if (!enforced) {
          throw StateError(
            'Could not enforce read-only permissions on the provider.',
          );
        }
      } else {
        await _downgradeProviderControlsForPolicy(
          policy,
          rememberMode:
              remember && _key.providerId == AcpBuiltinProviderIds.antigravity,
        );
      }
    }
    if (_disposed) return;
    // Keep the displayed policy aligned with the live effective tier if the
    // provider rejected a downgrade and remains in a broader mode.
    final effective = _effectivePermissionPolicy;
    if (effective != _permissionPolicy &&
        policy != AcpPermissionPolicy.readOnly &&
        effective.index > policy.index) {
      _permissionPolicy = effective;
      _syncPermissionPolicies();
      _update((state) => state.copyWith(permissionPolicy: effective));
    }
    // A handed-off chat approves on its own only when this one does.
    unawaited(_configureHandoff());
    if (_key.providerId == AcpBuiltinProviderIds.antigravity &&
        policy == AcpPermissionPolicy.ask &&
        effective.index > policy.index) {
      throw StateError('Antigravity did not switch to Ask.');
    }
    if (remember && _permissionPolicy == policy) {
      await _rememberPermissionPolicy(policy);
    }
  }

  bool _hasUnreconciledReadOnlyControls() {
    for (final option in _state.configOptions) {
      final currentPolicy = inferAcpPermissionPolicyFromOption(
        option,
        providerId: _key.providerId,
      );
      final desired = selectAcpPermissionOptionValue(
        option,
        AcpPermissionPolicy.readOnly,
      );
      if (desired == null) {
        if (acpPermissionPolicyCannotRemainUnchanged(
          currentPolicy: currentPolicy,
          targetPolicy: AcpPermissionPolicy.readOnly,
          dedicated: isAcpPermissionConfigOption(option),
        )) {
          return true;
        }
        continue;
      }
      final matches = switch (option) {
        AcpSelectConfigOption(:final currentValue) => desired == currentValue,
        AcpBooleanConfigOption(:final currentValue) => desired == currentValue,
        AcpUnknownConfigOption() => true,
      };
      if (!matches) return true;
    }
    final modeState = _state.modeState;
    final hasGenericPermissionMode = _state.configOptions
        .whereType<AcpSelectConfigOption>()
        .any(
          (opt) =>
              isAcpPermissionModeOption(opt) ||
              isAcpReadOnlyCapableModeOption(opt),
        );
    if (!hasGenericPermissionMode && modeState != null) {
      final currentPolicy = inferAcpPermissionPolicyFromModeState(
        modeState,
        providerId: _key.providerId,
      );
      final desiredMode = selectAcpPermissionModeId(
        modeState,
        AcpPermissionPolicy.readOnly,
      );
      if (desiredMode == null) {
        if (acpPermissionPolicyCannotRemainUnchanged(
          currentPolicy: currentPolicy,
          targetPolicy: AcpPermissionPolicy.readOnly,
        )) {
          return true;
        }
      } else if (desiredMode != modeState.currentModeId) {
        return true;
      }
    }
    return false;
  }

  Future<bool> _enforceReadOnlyProviderControls() async {
    if (_enforcingReadOnlyControls) return !_hasUnreconciledReadOnlyControls();
    _enforcingReadOnlyControls = true;
    try {
      const maxPasses = 4;
      for (var pass = 0; pass < maxPasses; pass++) {
        if (_disposed ||
            !_holdsAttachment ||
            _permissionPolicy != AcpPermissionPolicy.readOnly) {
          return true;
        }
        final changed = await _downgradeProviderControlsForPolicy(
          AcpPermissionPolicy.readOnly,
        );
        if (!changed || !_hasUnreconciledReadOnlyControls()) break;
      }
      if (_disposed ||
          !_holdsAttachment ||
          _permissionPolicy != AcpPermissionPolicy.readOnly) {
        return true;
      }
      if (!_hasUnreconciledReadOnlyControls()) return true;
      _diagnostics.warning(
        'acp.permissions',
        'read_only_enforcement_failed_stopping_provider',
        fields: {'hostId': _key.hostId},
      );
      await _manager.stopSession(_key);
      return false;
    } finally {
      _enforcingReadOnlyControls = false;
    }
  }

  Future<bool> _downgradeProviderControlsForPolicy(
    AcpPermissionPolicy targetPolicy, {
    bool rememberMode = false,
  }) async {
    var changed = false;
    final optionIds = [for (final opt in _state.configOptions) opt.id];
    for (final optionId in optionIds) {
      if (_disposed || !_holdsAttachment) return changed;
      final option = _state.configOptions
          .where((item) => item.id == optionId)
          .firstOrNull;
      if (option == null) continue;
      final currentPolicy = inferAcpPermissionPolicyFromOption(
        option,
        providerId: _key.providerId,
      );
      final needsDowngrade =
          targetPolicy == AcpPermissionPolicy.readOnly ||
          (currentPolicy != null && currentPolicy.index > targetPolicy.index);
      if (!needsDowngrade) continue;
      final desired = selectAcpPermissionOptionValue(option, targetPolicy);
      if (desired == null) continue;
      final alreadyApplied = switch (option) {
        AcpSelectConfigOption(:final currentValue) => desired == currentValue,
        AcpBooleanConfigOption(:final currentValue) => desired == currentValue,
        AcpUnknownConfigOption() => true,
      };
      if (alreadyApplied) continue;
      try {
        await setConfigOption(
          configId: option.id,
          value: desired,
          remember: rememberMode && option.id == 'mode',
          fromUserAction: false,
        );
        changed = true;
      } on Object catch (error) {
        _diagnostics.warning(
          'acp.permissions',
          'provider_option_downgrade_failed',
          fields: {'hostId': _key.hostId, 'errorType': error.runtimeType},
        );
      }
    }
    if (_disposed || !_holdsAttachment) return changed;
    final modeState = _state.modeState;
    final hasGenericPermissionMode = _state.configOptions
        .whereType<AcpSelectConfigOption>()
        .any(
          (opt) =>
              isAcpPermissionModeOption(opt) ||
              (targetPolicy == AcpPermissionPolicy.readOnly &&
                  isAcpReadOnlyCapableModeOption(opt)),
        );
    if (!hasGenericPermissionMode && modeState != null) {
      final currentPolicy = inferAcpPermissionPolicyFromModeState(
        modeState,
        providerId: _key.providerId,
      );
      final needsDowngrade =
          targetPolicy == AcpPermissionPolicy.readOnly ||
          (currentPolicy != null && currentPolicy.index > targetPolicy.index);
      if (needsDowngrade) {
        final desiredMode = selectAcpPermissionModeId(modeState, targetPolicy);
        if (desiredMode != null && desiredMode != modeState.currentModeId) {
          try {
            await setMode(
              desiredMode,
              remember: rememberMode,
              fromUserAction: false,
            );
            changed = true;
          } on Object catch (error) {
            _diagnostics.warning(
              'acp.permissions',
              'provider_mode_downgrade_failed',
              fields: {'hostId': _key.hostId, 'errorType': error.runtimeType},
            );
          }
        }
      }
    }
    return changed;
  }

  Future<void> _rememberPermissionPolicy(AcpPermissionPolicy policy) async {
    final store = _manager._agentConfig;
    if (store == null) return;
    try {
      await store.savePermissionPolicy(_key.hostId, _key.providerId, policy);
    } on Object catch (error) {
      _diagnostics.warning(
        'acp.agent_config',
        'save_permission_policy_failed',
        fields: {'hostId': _key.hostId, 'errorType': error.runtimeType},
      );
    }
  }

  // Replies for any selector can carry a full snapshot. A live mode report
  // received during the request wins, even when the user changed only effort.
  Future<List<AcpSessionConfigOption>> _requestConfigOption(
    String id,
    Object value, {
    Duration? timeout,
  }) async {
    final before = _currentModeUpdateCount;
    final options = await attachment.client.setConfigOption(
      sessionId: _key.acpSessionId,
      configId: id,
      value: value,
      timeout: timeout,
    );
    if (_key.providerId != AcpBuiltinProviderIds.antigravity ||
        options.isEmpty ||
        _disposed ||
        !_holdsAttachment) {
      return options;
    }
    _flushPendingSessionUpdates();
    final hasMode = options.any((option) => option.id == 'mode');
    if (_currentModeUpdateCount != before || (id != 'mode' && !hasMode)) {
      final mode = _modeOption(_state);
      return [
        for (final option in options)
          if (option.id == 'mode') ?mode else option,
        if (!hasMode) ?mode,
      ];
    }
    // A partial answer without a mode cannot confirm a mode request.
    if (id == 'mode' &&
        !options.whereType<AcpSelectConfigOption>().any(
          (option) => option.id == 'mode' && option.currentValue.isNotEmpty,
        )) {
      return const [];
    }
    return options;
  }

  Future<void> setConfigOption({
    required String configId,
    required Object value,
    bool remember = true,
    bool fromUserAction = true,
  }) async {
    _sessionSetupChangeCount++;
    final configSeqBefore = _configOptionUpdateCount;
    final antigravityMode =
        configId == 'mode' &&
        _key.providerId == AcpBuiltinProviderIds.antigravity;
    if (antigravityMode) _pendingAntigravityRestriction = null;
    final previousTargetOption = _state.configOptions
        .where((o) => o.id == configId)
        .firstOrNull;
    final previousModePolicy = inferAcpModePermissionPolicy(
      _state.configOptions,
      _state.modeState,
      providerId: _key.providerId,
    );
    _reseedActiveModelFromRemote = false;
    final preChangeActiveModel =
        _state.activeModel == null &&
            _state.promptStatus != AcpPromptStatus.idle
        ? _resolveReportedModel(_state)
        : null;
    final options = await _requestConfigOption(configId, value);
    final List<AcpSessionConfigOption> validationOptions;
    if (options.isNotEmpty) {
      _noteConfigChoice(
        configId,
        value,
        options,
        duringTurn: _state.promptStatus != AcpPromptStatus.idle,
      );
      _update(
        (s) => s.copyWith(
          activeModel: s.activeModel ?? preChangeActiveModel,
          configOptions: _configOptionsToShow(options),
          deferredConfigOptionIds: _deferredConfigValues.keys.toSet(),
        ),
      );
      validationOptions = options;
    } else {
      _flushPendingSessionUpdates();
      final hasAuthoritativeUpdate = _configOptionUpdateCount > configSeqBefore;
      if (hasAuthoritativeUpdate || antigravityMode) {
        // Validate against the authoritative config_option_update so a refused
        // change is not remembered.
        validationOptions = _state.configOptions;
      } else {
        // The provider acknowledged setConfigOption with an empty payload and
        // emitted no config_option_update; synthesize the acknowledged value
        // so permission reconciliation, bridge auto-approval, and subsequent
        // handoffs reflect the new policy.
        final synthesized = [
          for (final existing in _state.configOptions)
            if (existing.id == configId &&
                existing is AcpSelectConfigOption &&
                value is String)
              existing.withCurrentValue(value)
            else if (existing.id == configId &&
                existing is AcpBooleanConfigOption &&
                value is bool)
              existing.withCurrentValue(value)
            else
              existing,
        ];
        _update(
          (s) => s.copyWith(
            activeModel: s.activeModel ?? preChangeActiveModel,
            configOptions: synthesized,
            deferredConfigOptionIds: _deferredConfigValues.keys.toSet(),
          ),
        );
        validationOptions = const <AcpSessionConfigOption>[];
      }
    }
    final targetOption =
        _state.configOptions.where((o) => o.id == configId).firstOrNull ??
        previousTargetOption;
    final selectedReadOnlyMode =
        value is String && isAcpReadOnlyModeToken(value);
    final changedPermissionControl =
        !selectedReadOnlyMode &&
        (targetOption != null
            ? isAcpPermissionConfigOption(targetOption) ||
                  (targetOption is AcpSelectConfigOption &&
                      isAcpPermissionModeOption(targetOption))
            : isAcpPermissionConfigId(configId));
    _reconcileProviderPermissionPolicy(
      configOptions: _state.configOptions,
      modeState: _state.modeState,
      previousModePolicy: previousModePolicy,
      isExplicitOrLiveChange: true,
      fromUserAction: fromUserAction && changedPermissionControl,
    );
    final confirmedMode =
        !antigravityMode || _modeOption(_state)?.currentValue == value;
    if (!confirmedMode &&
        remember &&
        value is String &&
        (value == 'default' || value == 'plan')) {
      _pendingAntigravityRestriction = value;
    }
    if (remember &&
        confirmedMode &&
        _shouldRememberConfigOption(configId, value, validationOptions)) {
      if (fromUserAction && configId == 'mode') {
        await _rememberAntigravityRestriction(value);
      }
      await _rememberConfigOption(
        configId: configId,
        value: value,
        options: options.isNotEmpty ? options : _state.configOptions,
      );
    }
  }

  // Keep only a restrictive choice awaiting a later live confirmation.
  // Never grant or remember a more permissive mode from a pending request.
  String? _pendingAntigravityRestriction;

  void _confirmAntigravityRestriction() {
    final mode = _pendingAntigravityRestriction;
    if (mode == null || _currentAntigravityMode != mode) return;
    unawaited(
      _permissionChanges.run(() async {
        if (_disposed ||
            !_holdsAttachment ||
            _pendingAntigravityRestriction != mode ||
            _currentAntigravityMode != mode) {
          return;
        }
        _pendingAntigravityRestriction = null;
        await _rememberAntigravityRestriction(mode);
        await _rememberConfigOption(
          configId: 'mode',
          value: mode,
          options: _state.configOptions,
        );
      }),
    );
  }

  // A later Default or Plan pick supersedes an earlier local edit grant.
  Future<void> _rememberAntigravityRestriction(Object mode) async {
    if (_key.providerId != AcpBuiltinProviderIds.antigravity ||
        (mode != 'default' && mode != 'plan')) {
      return;
    }
    if (_permissionPolicy == AcpPermissionPolicy.autoAcceptEdits) {
      _permissionPolicy = AcpPermissionPolicy.ask;
      _syncPermissionPolicies();
      _update((s) => s.copyWith(permissionPolicy: _permissionPolicy));
      unawaited(_configureHandoff());
    }
    if (_permissionPolicy == AcpPermissionPolicy.ask) {
      await _rememberPermissionPolicy(AcpPermissionPolicy.ask);
    }
  }

  bool _shouldRememberConfigOption(
    String configId,
    Object value,
    List<AcpSessionConfigOption> options,
  ) {
    if (options.isEmpty || _deferredConfigValues.containsKey(configId)) {
      return true;
    }
    final answered = options.where((o) => o.id == configId).firstOrNull;
    if (answered == null) return true;
    return switch (answered) {
      AcpSelectConfigOption(:final currentValue) => currentValue == value,
      AcpBooleanConfigOption(:final currentValue) => currentValue == value,
      AcpUnknownConfigOption() => false,
    };
  }

  Future<AcpAgentConfigPreferences> _readSavedAgentConfig() async {
    final store = _manager._agentConfig;
    if (store == null) return AcpAgentConfigPreferences.empty;
    try {
      return await store.read(_key.hostId, _key.providerId);
    } on Object catch (error) {
      _diagnostics.warning(
        'acp.agent_config',
        'saved_config_read_failed',
        fields: {'hostId': _key.hostId, 'errorType': error.runtimeType},
      );
      return AcpAgentConfigPreferences.empty;
    }
  }

  Future<void> _rememberConfigOption({
    required String configId,
    required Object value,
    required List<AcpSessionConfigOption> options,
  }) async {
    final store = _manager._agentConfig;
    if (store == null) return;
    final matchingOption = options.where((o) => o.id == configId).firstOrNull;
    try {
      await store.saveConfigOption(
        _key.hostId,
        _key.providerId,
        configId: configId,
        value: value,
        optionOrder: [
          for (final option in orderAcpConfigOptionsForApply(options))
            option.id,
        ],
        isPermissionOption:
            _key.providerId == AcpBuiltinProviderIds.antigravity &&
                configId == 'mode'
            ? true
            : matchingOption == null
            ? null
            : isAcpPermissionConfigOption(matchingOption) ||
                  (matchingOption is AcpSelectConfigOption &&
                      isAcpPermissionModeOption(matchingOption)),
      );
    } on Object catch (error) {
      _diagnostics.warning(
        'acp.agent_config',
        'save_config_option_failed',
        fields: {'hostId': _key.hostId, 'errorType': error.runtimeType},
      );
    }
  }

  Future<void> _rememberConfirmedInitialConfigOptions(
    Map<String, Object> picks,
    List<AcpSessionConfigOption> resultOptions,
  ) async {
    final store = _manager._agentConfig;
    if (store == null || picks.isEmpty) return;
    final ignored = acpIgnoredInitialConfigOptions(
      picks,
      resultOptions,
    ).toSet();
    final confirmed = <String, Object>{
      for (final MapEntry(:key, :value) in picks.entries)
        if (!ignored.contains(key)) key: value,
    };
    // A restrictive launch override is scoped to this chat. Persisting it
    // here would silently disable the saved edit grant on the next launch.
    final saved = _savedConfigForNewSession;
    final savedMode = saved?.configOptions['mode'] ?? saved?.legacyModeId;
    if (_key.providerId == AcpBuiltinProviderIds.antigravity &&
        (confirmed['mode'] == 'default' || confirmed['mode'] == 'plan') &&
        (saved?.permissionPolicy == AcpPermissionPolicy.autoAcceptEdits ||
            savedMode == 'auto' ||
            savedMode == 'accept-edits')) {
      confirmed.remove('mode');
    }
    if (confirmed.isEmpty) return;
    final permissionIds = <String>{};
    final nonPermissionIds = <String>{};
    for (final option in resultOptions) {
      if (!confirmed.containsKey(option.id)) continue;
      if (isAcpPermissionConfigOption(option) ||
          (option is AcpSelectConfigOption &&
              isAcpPermissionModeOption(option))) {
        permissionIds.add(option.id);
      } else {
        nonPermissionIds.add(option.id);
      }
    }
    try {
      await store.saveConfigOptions(
        _key.hostId,
        _key.providerId,
        confirmed,
        optionOrder: [
          for (final option in orderAcpConfigOptionsForApply(resultOptions))
            option.id,
        ],
        permissionOptionIds: permissionIds,
        nonPermissionOptionIds: nonPermissionIds,
      );
    } on Object catch (error) {
      _diagnostics.warning(
        'acp.agent_config',
        'save_initial_config_options_failed',
        fields: {'hostId': _key.hostId, 'errorType': error.runtimeType},
      );
    }
  }

  Future<void> _rememberLegacyModel(String modelId) async {
    final store = _manager._agentConfig;
    if (store == null) return;
    try {
      await store.saveLegacyModel(_key.hostId, _key.providerId, modelId);
    } on Object catch (error) {
      _diagnostics.warning(
        'acp.agent_config',
        'save_legacy_model_failed',
        fields: {'hostId': _key.hostId, 'errorType': error.runtimeType},
      );
    }
  }

  Future<void> _rememberLegacyMode(String modeId) async {
    final store = _manager._agentConfig;
    if (store == null) return;
    try {
      await store.saveLegacyMode(_key.hostId, _key.providerId, modeId);
    } on Object catch (error) {
      _diagnostics.warning(
        'acp.agent_config',
        'save_legacy_mode_failed',
        fields: {'hostId': _key.hostId, 'errorType': error.runtimeType},
      );
    }
  }

  /// Restores remembered per-host, per-agent config on a freshly created
  /// session before it becomes ready. Uses a single overall deadline and logs
  /// failures so stale preferences never block launching a native window.
  Future<void> _applySavedSessionConfig({
    required AcpInitializeResult init,
    required bool Function()? cancelled,
  }) async {
    final saved = _savedConfigForNewSession;
    _savedConfigForNewSession = null;
    if (saved == null || saved.isEmpty || _key.acpSessionId.isEmpty) {
      return;
    }
    const totalBudget = Duration(seconds: 15);
    final elapsed = Stopwatch()..start();
    Duration? remainingBudget() {
      final remaining = totalBudget - elapsed.elapsed;
      return remaining > Duration.zero ? remaining : null;
    }

    var applied = 0;
    var failed = 0;
    var appliedLegacyModel = false;

    // Restore legacy model before scanning generic configOptions so agents
    // using legacy models alongside generic effort options expose the saved
    // model's effort choices before effort is validated.
    final savedModelId = saved.legacyModelId;
    final hasGenericModel = _state.configOptions.any(isAcpModelConfigOption);
    final modelState = _state.modelState;
    if (!_disposed &&
        _holdsAttachment &&
        cancelled?.call() != true &&
        savedModelId != null &&
        !hasGenericModel &&
        modelState != null &&
        modelState.currentModelId != savedModelId &&
        modelState.availableModels.any((m) => m.id == savedModelId)) {
      final timeout = remainingBudget();
      if (timeout != null) {
        try {
          await attachment.client.setModel(
            sessionId: _key.acpSessionId,
            modelId: savedModelId,
            timeout: timeout,
          );
          applied++;
          appliedLegacyModel = true;
          if (_disposed || !_holdsAttachment) return;
          _flushPendingSessionUpdates();
          final latestModels = _state.modelState;
          if (latestModels != null &&
              latestModels.currentModelId != savedModelId) {
            _update(
              (s) => s.copyWith(
                modelState: _withCurrentModel(latestModels, savedModelId),
              ),
            );
          }
        } on AcpConnectionClosedException {
          rethrow;
        } on Object catch (error) {
          failed++;
          _diagnostics.warning(
            'acp.agent_config',
            'saved_legacy_model_apply_failed',
            fields: {
              'hostId': _key.hostId,
              'errorType': error.runtimeType,
              if (error is AcpRemoteException) 'errorCode': error.code,
            },
          );
        }
      }
    }

    final explicitPicks = _workspace.initialConfigOptions;
    if ((!init.agentCapabilities.session.options || appliedLegacyModel) &&
        saved.configOptions.isNotEmpty) {
      final attempted = <String>{};
      while (!_disposed && _holdsAttachment && cancelled?.call() != true) {
        final timeout = remainingBudget();
        if (timeout == null) break;
        final ordered = orderAcpConfigOptionsForApply(_state.configOptions);
        AcpSessionConfigOption? nextOption;
        Object? nextValue;
        for (final option in ordered) {
          if (attempted.contains(option.id)) continue;
          if (_skipSavedPermissionOptions &&
              (saved.permissionOptionIds.contains(option.id) ||
                  isAcpPermissionConfigOption(option) ||
                  (option is AcpSelectConfigOption &&
                      (isAcpPermissionModeOption(option) ||
                          (_permissionPolicy == AcpPermissionPolicy.readOnly &&
                              (isAcpSandboxSelectConfigOption(option) ||
                                  isAcpReadOnlyCapableModeOption(option))))))) {
            continue;
          }
          // Explicit launch picks win over remembered defaults.
          if (explicitPicks.containsKey(option.id)) continue;
          final desired = saved.configOptions[option.id];
          if (desired == null) continue;
          final shouldApply = switch (option) {
            AcpSelectConfigOption(:final currentValue) =>
              desired is String &&
                  desired != currentValue &&
                  option.offers(desired),
            AcpBooleanConfigOption(:final currentValue) =>
              desired is bool && desired != currentValue,
            AcpUnknownConfigOption() => false,
          };
          if (shouldApply) {
            attempted.add(option.id);
            nextOption = option;
            nextValue = desired;
            break;
          }
        }
        if (nextOption == null || nextValue == null) break;
        try {
          final updated = await _requestConfigOption(
            nextOption.id,
            nextValue,
            timeout: timeout,
          );
          applied++;
          if (_disposed || !_holdsAttachment) return;
          if (updated.isNotEmpty) {
            _update(
              (s) => s.copyWith(
                configOptions: _configOptionsToShow(
                  _bounded(updated, _maxSessionListEntries),
                ),
                deferredConfigOptionIds: _deferredConfigValues.keys.toSet(),
              ),
            );
          } else {
            _flushPendingSessionUpdates();
          }
        } on AcpConnectionClosedException {
          rethrow;
        } on Object catch (error) {
          failed++;
          _diagnostics.warning(
            'acp.agent_config',
            'saved_config_option_apply_failed',
            fields: {
              'hostId': _key.hostId,
              'errorType': error.runtimeType,
              if (error is AcpRemoteException) 'errorCode': error.code,
            },
          );
        }
      }
    }

    final pickedMode = explicitPicks['mode'];
    final savedModeId =
        _key.providerId == AcpBuiltinProviderIds.antigravity &&
            pickedMode is String
        ? pickedMode
        : saved.legacyModeId;
    final modeState = _state.modeState;
    final legacyModeIsEffort =
        modeState != null && isAcpLegacyModeEffort(modeState);
    final legacyModeIsPermission =
        modeState != null &&
        (isAcpPermissionModeState(modeState) ||
            (_permissionPolicy == AcpPermissionPolicy.readOnly &&
                isAcpReadOnlyCapableModeState(modeState)));
    final legacyModeCoveredByGeneric = legacyModeIsEffort
        ? _state.configOptions.whereType<AcpSelectConfigOption>().any(
            isAcpEffortConfigOption,
          )
        : _state.configOptions.whereType<AcpSelectConfigOption>().any(
            isAcpGenericModeConfigOption,
          );
    if (!_disposed &&
        _holdsAttachment &&
        cancelled?.call() != true &&
        savedModeId != null &&
        !(_skipSavedPermissionOptions && legacyModeIsPermission) &&
        !legacyModeCoveredByGeneric &&
        modeState != null &&
        modeState.currentModeId != savedModeId &&
        modeState.availableModes.any((m) => m.id == savedModeId)) {
      final timeout = remainingBudget();
      if (timeout != null) {
        try {
          await _requestLegacyMode(savedModeId, timeout: timeout);
          applied++;
          if (_disposed || !_holdsAttachment) return;
        } on AcpConnectionClosedException {
          rethrow;
        } on Object catch (error) {
          failed++;
          _diagnostics.warning(
            'acp.agent_config',
            'saved_legacy_mode_apply_failed',
            fields: {
              'hostId': _key.hostId,
              'errorType': error.runtimeType,
              if (error is AcpRemoteException) 'errorCode': error.code,
            },
          );
        }
      }
    }

    if (applied > 0 || failed > 0) {
      _diagnostics.info(
        'acp.agent_config',
        'saved_config_applied',
        fields: {'hostId': _key.hostId, 'applied': applied, 'failed': failed},
      );
    }
    if (applied > 0) {
      _reconcileProviderPermissionPolicy(
        configOptions: _state.configOptions,
        modeState: _state.modeState,
        previousModePolicy: null,
        isExplicitOrLiveChange: false,
      );
    }
  }

  /// Applies the parent session's inherited permission policy to the target
  /// agent's provider-side permission config options or permission-bearing
  /// mode on a direct chat handoff, without overwriting saved preferences.
  Future<void> _applyInheritedPermissionPolicy({
    required bool Function()? cancelled,
  }) async {
    if (!_applyInheritedPermissions) return;
    final targetPolicy = _permissionPolicy;
    try {
      if (_disposed ||
          !_holdsAttachment ||
          cancelled?.call() == true ||
          _key.acpSessionId.isEmpty) {
        return;
      }
      const timeout = Duration(seconds: 10);
      const maxReconcilePasses = 4;
      for (var pass = 0; pass < maxReconcilePasses; pass++) {
        final optionIds = [for (final opt in _state.configOptions) opt.id];
        var changed = false;
        for (final optionId in optionIds) {
          if (_disposed || !_holdsAttachment || cancelled?.call() == true) {
            return;
          }
          final option = _state.configOptions
              .where((item) => item.id == optionId)
              .firstOrNull;
          if (option == null) continue;
          final currentPolicy = inferAcpPermissionPolicyFromOption(
            option,
            providerId: _key.providerId,
          );
          final isDowngrade =
              targetPolicy == AcpPermissionPolicy.readOnly ||
              (currentPolicy != null &&
                  currentPolicy.index > targetPolicy.index);
          if (pass > 0 && !isDowngrade) continue;
          final desired = selectAcpPermissionOptionValue(option, targetPolicy);
          if (desired == null) {
            if (acpPermissionPolicyCannotRemainUnchanged(
              currentPolicy: currentPolicy,
              targetPolicy: targetPolicy,
              dedicated: isAcpPermissionConfigOption(option),
            )) {
              throw _LaunchException(
                _key,
                const AcpSessionError(
                  kind: AcpSessionErrorKind.protocol,
                  message:
                      'Target agent does not offer a selectable permission '
                      'restriction for the requested policy.',
                ),
              );
            }
            continue;
          }
          final alreadyApplied = switch (option) {
            AcpSelectConfigOption(:final currentValue) =>
              desired == currentValue,
            AcpBooleanConfigOption(:final currentValue) =>
              desired == currentValue,
            AcpUnknownConfigOption() => true,
          };
          if (alreadyApplied) continue;
          _sessionSetupChangeCount++;
          final configSeqBefore = _configOptionUpdateCount;
          try {
            final updated = await _requestConfigOption(
              option.id,
              desired,
              timeout: timeout,
            );
            if (_disposed || !_holdsAttachment) return;
            final List<AcpSessionConfigOption> validationOptions;
            if (updated.isNotEmpty) {
              final shown = _configOptionsToShow(
                _bounded(updated, _maxSessionListEntries),
              );
              _update(
                (s) => s.copyWith(
                  configOptions: shown,
                  deferredConfigOptionIds: _deferredConfigValues.keys.toSet(),
                ),
              );
              validationOptions = updated;
            } else {
              _flushPendingSessionUpdates();
              final hasAuthoritativeUpdate =
                  _configOptionUpdateCount > configSeqBefore;
              if (hasAuthoritativeUpdate ||
                  (_key.providerId == AcpBuiltinProviderIds.antigravity &&
                      option.id == 'mode')) {
                validationOptions = _state.configOptions;
              } else {
                // The agent acknowledged setConfigOption with an empty payload
                // and emitted no update; synthesize the acknowledged choice so
                // downstream policy derivation (such as _configureHandoff) does
                // not read a stale pre-downgrade YOLO value.
                final synthesized = [
                  for (final existing in _state.configOptions)
                    if (existing.id == option.id &&
                        existing is AcpSelectConfigOption &&
                        desired is String)
                      existing.withCurrentValue(desired)
                    else if (existing.id == option.id &&
                        existing is AcpBooleanConfigOption &&
                        desired is bool)
                      existing.withCurrentValue(desired)
                    else
                      existing,
                ];
                _update(
                  (s) => s.copyWith(
                    configOptions: synthesized,
                    deferredConfigOptionIds: _deferredConfigValues.keys.toSet(),
                  ),
                );
                validationOptions = const <AcpSessionConfigOption>[];
              }
            }
            if (isDowngrade && validationOptions.isNotEmpty) {
              final reported = validationOptions
                  .where((item) => item.id == option.id)
                  .firstOrNull;
              final keptUnchanged = switch (reported) {
                AcpSelectConfigOption(:final currentValue) =>
                  currentValue != desired,
                AcpBooleanConfigOption(:final currentValue) =>
                  currentValue != desired,
                _ => false,
              };
              if (keptUnchanged) {
                throw _LaunchException(
                  _key,
                  const AcpSessionError(
                    kind: AcpSessionErrorKind.protocol,
                    message:
                        'Target agent did not apply the inherited permission '
                        'restriction.',
                    retryable: true,
                  ),
                );
              }
            }
            changed = true;
          } on AcpConnectionClosedException {
            rethrow;
          } on _LaunchException {
            rethrow;
          } on Object catch (error) {
            _diagnostics.warning(
              'acp.handoff',
              'inherited_permission_option_failed',
              fields: {'hostId': _key.hostId, 'errorType': error.runtimeType},
            );
            if (isDowngrade) {
              throw _LaunchException(
                _key,
                const AcpSessionError(
                  kind: AcpSessionErrorKind.protocol,
                  message:
                      'Could not apply inherited permission restrictions to '
                      'the target agent.',
                  retryable: true,
                ),
              );
            }
          }
        }
        final modeState = _state.modeState;
        final hasGenericPermissionMode = _state.configOptions
            .whereType<AcpSelectConfigOption>()
            .any(
              (opt) =>
                  isAcpPermissionModeOption(opt) ||
                  (targetPolicy == AcpPermissionPolicy.readOnly &&
                      isAcpReadOnlyCapableModeOption(opt)),
            );
        if (!_disposed &&
            _holdsAttachment &&
            cancelled?.call() != true &&
            !hasGenericPermissionMode &&
            modeState != null) {
          final currentPolicy = inferAcpPermissionPolicyFromModeState(
            modeState,
            providerId: _key.providerId,
          );
          final isDowngrade =
              targetPolicy == AcpPermissionPolicy.readOnly ||
              (currentPolicy != null &&
                  currentPolicy.index > targetPolicy.index);
          if (pass == 0 || isDowngrade) {
            final desiredMode = selectAcpPermissionModeId(
              modeState,
              targetPolicy,
            );
            if (desiredMode == null) {
              if (acpPermissionPolicyCannotRemainUnchanged(
                currentPolicy: currentPolicy,
                targetPolicy: targetPolicy,
              )) {
                throw _LaunchException(
                  _key,
                  const AcpSessionError(
                    kind: AcpSessionErrorKind.protocol,
                    message:
                        'Target agent does not offer a selectable mode '
                        'restriction for the requested policy.',
                  ),
                );
              }
            } else if (desiredMode != modeState.currentModeId) {
              _sessionSetupChangeCount++;
              try {
                final confirmed = await _requestLegacyMode(
                  desiredMode,
                  timeout: timeout,
                );
                if (_disposed || !_holdsAttachment) return;
                if (isDowngrade && !confirmed) {
                  throw _LaunchException(
                    _key,
                    const AcpSessionError(
                      kind: AcpSessionErrorKind.protocol,
                      message:
                          'Target agent did not apply the inherited '
                          'permission restriction.',
                      retryable: true,
                    ),
                  );
                }
                changed = true;
              } on AcpConnectionClosedException {
                rethrow;
              } on _LaunchException {
                rethrow;
              } on Object catch (error) {
                _diagnostics.warning(
                  'acp.handoff',
                  'inherited_permission_mode_failed',
                  fields: {
                    'hostId': _key.hostId,
                    'errorType': error.runtimeType,
                  },
                );
                if (isDowngrade) {
                  throw _LaunchException(
                    _key,
                    const AcpSessionError(
                      kind: AcpSessionErrorKind.protocol,
                      message:
                          'Could not apply inherited permission restrictions '
                          'to the target agent.',
                      retryable: true,
                    ),
                  );
                }
              }
            }
          }
        }
        if (!changed) break;
      }

      if (_disposed || !_holdsAttachment || cancelled?.call() == true) return;
      for (final option in _state.configOptions) {
        final currentPolicy = inferAcpPermissionPolicyFromOption(
          option,
          providerId: _key.providerId,
        );
        final desired = selectAcpPermissionOptionValue(option, targetPolicy);
        if (desired == null) {
          if (acpPermissionPolicyCannotRemainUnchanged(
            currentPolicy: currentPolicy,
            targetPolicy: targetPolicy,
            dedicated: isAcpPermissionConfigOption(option),
          )) {
            throw _LaunchException(
              _key,
              const AcpSessionError(
                kind: AcpSessionErrorKind.protocol,
                message:
                    'Target agent permission controls could not be reconciled '
                    'with the requested policy.',
              ),
            );
          }
          continue;
        }
        final isDowngrade =
            targetPolicy == AcpPermissionPolicy.readOnly ||
            (currentPolicy != null && currentPolicy.index > targetPolicy.index);
        final matches = switch (option) {
          AcpSelectConfigOption(:final currentValue) => desired == currentValue,
          AcpBooleanConfigOption(:final currentValue) =>
            desired == currentValue,
          AcpUnknownConfigOption() => true,
        };
        if (isDowngrade && !matches) {
          throw _LaunchException(
            _key,
            const AcpSessionError(
              kind: AcpSessionErrorKind.protocol,
              message:
                  'Target agent permission controls could not be reconciled '
                  'with the requested policy.',
              retryable: true,
            ),
          );
        }
      }
      final finalModeState = _state.modeState;
      final finalHasGenericPermissionMode = _state.configOptions
          .whereType<AcpSelectConfigOption>()
          .any(
            (opt) =>
                isAcpPermissionModeOption(opt) ||
                (targetPolicy == AcpPermissionPolicy.readOnly &&
                    isAcpReadOnlyCapableModeOption(opt)),
          );
      if (!finalHasGenericPermissionMode && finalModeState != null) {
        final currentPolicy = inferAcpPermissionPolicyFromModeState(
          finalModeState,
          providerId: _key.providerId,
        );
        final desiredMode = selectAcpPermissionModeId(
          finalModeState,
          targetPolicy,
        );
        if (desiredMode == null) {
          if (acpPermissionPolicyCannotRemainUnchanged(
            currentPolicy: currentPolicy,
            targetPolicy: targetPolicy,
          )) {
            throw _LaunchException(
              _key,
              const AcpSessionError(
                kind: AcpSessionErrorKind.protocol,
                message:
                    'Target agent mode could not be reconciled with the '
                    'requested policy.',
              ),
            );
          }
        } else {
          final isDowngrade =
              targetPolicy == AcpPermissionPolicy.readOnly ||
              (currentPolicy != null &&
                  currentPolicy.index > targetPolicy.index);
          if (isDowngrade && desiredMode != finalModeState.currentModeId) {
            throw _LaunchException(
              _key,
              const AcpSessionError(
                kind: AcpSessionErrorKind.protocol,
                message:
                    'Target agent mode could not be reconciled with the '
                    'requested policy.',
                retryable: true,
              ),
            );
          }
        }
      }
      // Auto can also approve commands. The local edits tier alone cannot
      // confirm an edits-only handoff if Antigravity ignored the downgrade.
      if (_key.providerId == AcpBuiltinProviderIds.antigravity &&
          targetPolicy != AcpPermissionPolicy.yolo &&
          _currentAntigravityMode == 'auto') {
        throw _LaunchException(
          _key,
          const AcpSessionError(
            kind: AcpSessionErrorKind.protocol,
            message: 'Antigravity did not apply the inherited permission restriction.',
            retryable: true,
          ),
        );
      }
    } finally {
      _applyInheritedPermissions = false;
    }
  }

  /// Records that [value] was chosen for [configId], and that the agent
  /// answered the choice with [options].
  ///
  /// An agent can accept a change while a turn runs and apply it when the
  /// turn ends: its answer still lists the old value, and it reports the
  /// new one then. The choice shows meanwhile, marked as not yet in force.
  /// It replaces an earlier choice that was waiting, whichever device made
  /// either.
  void _noteConfigChoice(
    String configId,
    Object value,
    List<AcpSessionConfigOption> options, {
    required bool duringTurn,
  }) {
    _deferredConfigValues.remove(configId);
    // agy mode controls permissions. Keep showing the confirmed mode until
    // the agent reports the change, even after the current turn ends.
    if (configId == 'mode' &&
        _key.providerId == AcpBuiltinProviderIds.antigravity) {
      return;
    }
    if (value is! String || !duringTurn) return;
    final answered = options
        .whereType<AcpSelectConfigOption>()
        .where((option) => option.id == configId)
        .firstOrNull;
    if (answered != null &&
        answered.currentValue != value &&
        answered.offers(value)) {
      _deferredConfigValues[configId] = (
        value: value,
        replaces: answered.currentValue,
      );
    }
  }

  /// [options] as the agent reports them, with each choice it has accepted
  /// and not applied yet ([_deferredConfigValues]) shown as selected. A
  /// choice the agent now reports is no longer deferred. Nor is one whose
  /// setting the agent reports with a third value, neither the choice nor
  /// what the choice replaced: something else changed the setting since,
  /// and the report is what is in force.
  ///
  /// Copilot Fusion is left out where Copilot lists it but cannot run it.
  List<AcpSessionConfigOption> _configOptionsToShow(
    List<AcpSessionConfigOption> options,
  ) {
    final offered = withoutUnavailableCopilotFusion(_key.providerId, options);
    if (_deferredConfigValues.isEmpty) return offered;
    return [
      for (final option in offered)
        if (option is AcpSelectConfigOption)
          switch (_deferredConfigValues[option.id]) {
            null => option,
            (:final value, :final replaces)
                when option.currentValue == replaces && option.offers(value) =>
              option.withCurrentValue(value),
            _ => _settledConfigOption(option),
          }
        else
          option,
    ];
  }

  AcpSessionConfigOption _settledConfigOption(AcpSelectConfigOption option) {
    _deferredConfigValues.remove(option.id);
    return option;
  }

  /// [models] with [modelId] in use. Copilot Fusion stays listed while it is
  /// in use, so a switch away from it can be what drops it.
  AcpModelState? _withCurrentModel(AcpModelState models, String modelId) =>
      withoutUnavailableCopilotFusionModel(
        _key.providerId,
        AcpModelState(
          currentModelId: modelId,
          availableModels: models.availableModels,
          meta: models.meta,
          extensions: models.extensions,
        ),
      );

  /// Resolves the agent-reported model for [state], ignoring any deferred
  /// mid-turn selection so the running turn's model is preserved.
  AcpActiveModel? _resolveReportedModel([AcpSessionState? state]) {
    final target = state ?? _state;
    return resolveAcpSessionModel(
      providerId: _key.providerId,
      configOptions: target.configOptions,
      modelState: target.modelState,
      overrideOptionValues: _deferredConfigValues.isEmpty
          ? const <String, String>{}
          : {
              for (final entry in _deferredConfigValues.entries)
                entry.key: entry.value.replaces,
            },
    );
  }

  /// Locks the in-use model for a turn that is about to start and records a
  /// timeline model-change marker when the model changed since the prior turn.
  _TurnModelChange _beginTurnModel({
    required bool recordChange,
    String? beforeMessageId,
  }) {
    _copilotBridge?.discardPendingFusion();
    _reseedActiveModelFromRemote = false;
    final previousModel = _state.activeModel;
    final nextModel =
        _resolveReportedModel(_state) ??
        (previousModel?.routedModel == null
            ? previousModel
            : AcpActiveModel(
                id: previousModel!.id,
                label: previousModel.label,
              ));
    final change = _TurnModelChange(
      activeModel: nextModel,
      previousModel: previousModel,
    );
    _currentModelChange = recordChange ? change : null;
    if (recordChange &&
        nextModel != null &&
        previousModel != null &&
        !previousModel.sameModelAs(nextModel) &&
        previousModel.label != nextModel.label) {
      change.recordMarker(
        _timelineBuilder.appendModelChange(
          previousModelLabel: previousModel.label,
          modelLabel: nextModel.label,
          previousModelId: previousModel.id,
          modelId: nextModel.id,
          beforeMessageId: beforeMessageId,
        ),
      );
    }
    return change;
  }

  /// Seeds [AcpSessionState.activeModel] once a session has conversation
  /// history or an active turn, refreshes its display label when the same
  /// model identifier gains a human-readable name later in setup, or
  /// re-establishes the baseline from remote state after a detach/reload.
  void _syncActiveModelMetadata({bool fromRemote = false}) {
    if (_isActivelyLoadingSession || _historyReplayPublicationHeld) return;
    final reported = _resolveReportedModel(_state);
    if (reported == null) return;
    final hasActivity =
        _state.promptStatus != AcpPromptStatus.idle ||
        _state.timeline.entries.isNotEmpty ||
        _state.lastTurnUsage != null;
    if (_reseedActiveModelFromRemote && fromRemote && hasActivity) {
      _reseedActiveModelFromRemote = false;
      if (_state.activeModel != reported) {
        _state = _state.copyWith(activeModel: reported);
      }
      return;
    }
    final current = _state.activeModel;
    if (current == null) {
      if (hasActivity) {
        _state = _state.copyWith(activeModel: reported);
      }
      return;
    }
    if (current.sameModelAs(reported) && current.label != reported.label) {
      _state = _state.copyWith(activeModel: reported);
    }
  }

  // A live update wins over the RPC result. Only a bare acknowledgement
  // without a live update implies that the requested mode took effect.
  Future<bool> _requestLegacyMode(String requested, {Duration? timeout}) async {
    final before = _currentModeUpdateCount;
    final reported = await attachment.client.setMode(
      sessionId: _key.acpSessionId,
      modeId: requested,
      timeout: timeout,
    );
    if (_disposed || !_holdsAttachment) return false;
    _flushPendingSessionUpdates();
    final modes = _state.modeState;
    if (before != _currentModeUpdateCount) {
      return _key.providerId == AcpBuiltinProviderIds.antigravity
          ? _currentAntigravityMode == requested
          : modes?.currentModeId == requested;
    }
    final active = reported ?? requested;
    if (modes != null) {
      _update((s) => _withReportedMode(s, active));
    }
    return active == requested;
  }

  AcpSessionState _withReportedMode(
    AcpSessionState state,
    String id, {
    bool live = true,
  }) {
    final modes = state.modeState;
    final selector =
        live && _key.providerId == AcpBuiltinProviderIds.antigravity
        ? _modeOption(state)
        : null;
    return state.copyWith(
      modeState: modes == null
          ? null
          : AcpSessionModeState(
              currentModeId: id,
              availableModes: modes.availableModes,
              meta: modes.meta,
              extensions: modes.extensions,
            ),
      configOptions:
          selector != null && selector.currentValue != id && selector.offers(id)
          ? [
              for (final option in state.configOptions)
                if (identical(option, selector))
                  selector.withCurrentValue(id)
                else
                  option,
            ]
          : state.configOptions,
    );
  }

  Future<void> setMode(
    String modeId, {
    bool remember = true,
    bool fromUserAction = true,
  }) async {
    _sessionSetupChangeCount++;
    _pendingAntigravityRestriction = null;
    final previousModePolicy = inferAcpModePermissionPolicy(
      _state.configOptions,
      _state.modeState,
      providerId: _key.providerId,
    );
    final confirmed = await _requestLegacyMode(modeId);
    if (_disposed || !_holdsAttachment) return;
    final changedPermissionMode =
        _state.modeState != null &&
        isAcpPermissionModeState(_state.modeState!) &&
        !isAcpReadOnlyModeToken(modeId);
    _reconcileProviderPermissionPolicy(
      configOptions: _state.configOptions,
      modeState: _state.modeState,
      previousModePolicy: previousModePolicy,
      isExplicitOrLiveChange: true,
      fromUserAction: fromUserAction && changedPermissionMode,
    );
    if (remember &&
        !confirmed &&
        _key.providerId == AcpBuiltinProviderIds.antigravity &&
        (modeId == 'default' || modeId == 'plan')) {
      _pendingAntigravityRestriction = modeId;
    }
    if (remember && confirmed) {
      if (_key.providerId == AcpBuiltinProviderIds.antigravity) {
        if (fromUserAction) await _rememberAntigravityRestriction(modeId);
        await _rememberConfigOption(
          configId: 'mode',
          value: modeId,
          options: _state.configOptions,
        );
      } else {
        await _rememberLegacyMode(modeId);
      }
    }
  }

  Future<void> setModel(String modelId) async {
    _sessionSetupChangeCount++;
    _reseedActiveModelFromRemote = false;
    if (_state.activeModel == null &&
        _state.promptStatus != AcpPromptStatus.idle) {
      final snapshot = _resolveReportedModel(_state);
      if (snapshot != null) {
        _update((s) => s.copyWith(activeModel: s.activeModel ?? snapshot));
      }
    }
    await attachment.client.setModel(
      sessionId: _key.acpSessionId,
      modelId: modelId,
    );
    await _rememberLegacyModel(modelId);
  }

  Future<void> closeRemoteSession() async {
    try {
      await attachment.client.closeSession(_key.acpSessionId);
    } on AcpUnsupportedCapabilityException {
      // Closing is optional; ignore when unsupported.
    } on Object catch (error) {
      _diagnostics.warning(
        'acp.session',
        'close_failed',
        fields: {'errorType': error.runtimeType},
      );
      rethrow;
    }
  }

  Future<void> deleteRemoteSession() async {
    try {
      await attachment.client.deleteSession(_key.acpSessionId);
    } on AcpUnsupportedCapabilityException {
      // Deleting is optional; ignore when unsupported.
    } on Object catch (error) {
      _diagnostics.warning(
        'acp.session',
        'delete_failed',
        fields: {'errorType': error.runtimeType},
      );
      rethrow;
    }
  }

  Future<void> archiveRemoteSession() async {
    try {
      await attachment.client.archiveSession(_key.acpSessionId);
      _diagnostics.info('acp.session', 'session_archived');
    } on AcpRemoteException catch (error) {
      if (error.code == -32002) {
        _diagnostics.info(
          'acp.session',
          'archive_not_found',
          fields: {'errorCode': error.code},
        );
        return;
      }
      _diagnostics.warning(
        'acp.session',
        'archive_failed',
        fields: {'errorType': error.runtimeType, 'errorCode': error.code},
      );
      rethrow;
    } on Object catch (error) {
      _diagnostics.warning(
        'acp.session',
        'archive_failed',
        fields: {'errorType': error.runtimeType},
      );
      rethrow;
    }
  }

  Future<AcpSessionLaunchResult> fork({
    String? cursorId,
    AcpSessionCursor? paged,
  }) async {
    // The fork runs outside the lifecycle queue: a session selected while it
    // ran stays selected.
    final selectedBefore = _manager._selectedKeyValue;
    try {
      final workspace = await _workspaceSetup(null);
      final result = await attachment.client.forkSession(
        sessionId: _key.acpSessionId,
        cwd: _cwd,
        cursorId: cursorId,
        instructions: workspace.instructions,
        systemPromptMode: workspace.systemPromptMode,
        mcpServers: workspace.mcpServers,
        additionalDirectories: workspace.additionalDirectories,
      );
      final newId = result.sessionId;
      if (newId == null || newId.isEmpty) {
        return AcpSessionLaunchFailed(
          _key,
          const AcpSessionError(
            kind: AcpSessionErrorKind.protocol,
            message: 'The agent did not return a forked session id.',
          ),
        );
      }
      final forkController = _SessionController(
        manager: _manager,
        origin: _origin,
        attachment: attachment,
        providerLabel: _providerLabel,
        launchArgv: _launchArgv,
        cwd: _cwd,
        workspace: _workspace,
        clock: _clock,
        diagnostics: _diagnostics,
        permissionPolicy: _permissionPolicy,
        preserveHostYoloPermissions: _preserveHostYoloPermissions,
        freshBridge: false,
        hadConfirmedHistory: !canFallbackToFreshSessionOnMissing,
        detachedTurnPollInterval: _detachedTurnPollInterval,
      ).._acquireLease(attachment);
      final key = await forkController.adoptForked(
        hostId: _key.hostId,
        providerId: _key.providerId,
        bridgeId: _key.bridgeId,
        acpSessionId: newId,
        setupResult: result,
      );
      // Teardown may have run meanwhile without seeing the fork: release it
      // here rather than publish it.
      if (_manager._disposed) {
        await forkController.disposeLocal(permanent: false);
        return AcpSessionLaunchFailed(
          _key,
          _mapClientError(const AcpConnectionClosedException()),
        );
      }
      _manager._controllers[key.value] = forkController;
      final selected = _manager._selectedKeyValue;
      if (selected == null ||
          selected == selectedBefore ||
          selected == _key.value) {
        _manager._select(key.value);
      } else {
        _manager._emit();
      }
      await _manager._recordRecent(forkController.state);
      return AcpSessionLaunchStarted(key);
    } on AcpUnsupportedCapabilityException {
      return AcpSessionLaunchFailed(
        _key,
        const AcpSessionError(
          kind: AcpSessionErrorKind.unsupportedCapability,
          message: 'This agent does not support forking sessions.',
        ),
      );
    } on AcpRemoteException catch (error) {
      if (cursorId == null || error.code != -32602) {
        return AcpSessionLaunchFailed(_key, _mapClientError(error));
      }
      _withdrawCursor(
        sessionCursor(cursorId, paged) ?? AcpSessionCursor(cursorId: cursorId),
      );
      return AcpSessionLaunchFailed(
        _key,
        AcpSessionManager._staleForkCursorError,
      );
    } on Object catch (error) {
      return AcpSessionLaunchFailed(_key, _mapClientError(error));
    }
  }

  /// Adopts an already-forked session id onto a fresh controller that shares
  /// the parent's bridge attachment.
  Future<AcpSessionKey> adoptForked({
    required int hostId,
    required String providerId,
    required String bridgeId,
    required String acpSessionId,
    required AcpSessionSetupResult setupResult,
  }) async {
    final now = _clock();
    _key = AcpSessionKey.of(
      hostId: hostId,
      providerId: providerId,
      bridgeId: bridgeId,
      acpSessionId: acpSessionId,
    );
    _setOpenSessionId(acpSessionId);
    _state = AcpSessionState(
      key: _key,
      providerLabel: _providerLabel,
      cwd: _cwd,
      status: AcpConnectionStatus.ready,
      permissionPolicy: _permissionPolicy,
      createdAt: now,
      lastActivityAt: now,
      initialization: attachment.initialization,
      authMethods: attachment.initialization?.authMethods ?? const [],
    );
    attachment.capabilityService?.setSessionPermissionPolicy(
      acpSessionId,
      _permissionPolicy,
    );
    unawaited(_configureHandoff());
    _syncAllowedRoots();
    _applySetupResult(setupResult);
    _subscribeTransport();
    _subscribeSessionStreams();
    return _key;
  }

  /// Detaches locally while leaving the remote bridge running.
  ///
  /// Idempotent: calling it again after the session is already detached (or has
  /// no lease) is a no-op and never decrements the shared attachment's
  /// reference count a second time. A detached original therefore can never
  /// stop a bridge still used by a fork.
  Future<void> detach(AcpDetachReason reason) async {
    _startedEmptyWithoutHistory = false;
    _loadedHistoryCleanly = false;
    if (!_holdsAttachment) {
      if (_state.remoteWriter != null) return;
      if (_state.status == AcpConnectionStatus.failed) {
        // A reattach that failed on its transport before this detach ran,
        // most often because the connection was lost, ends detached for this
        // detach's reason: a lost connection leaves it to reattach with the
        // connection, and a user or lock detach queued first still counts.
        final kind = _state.error?.kind;
        if (kind == AcpSessionErrorKind.transport ||
            kind == AcpSessionErrorKind.timeout) {
          _update(
            (s) => s.copyWith(
              status: AcpConnectionStatus.detached,
              detachReason: reason,
              clearError: true,
            ),
          );
        }
        return;
      }
      // Already detached. A detach by the user or the lock replaces the
      // reason. A lost connection only fills in a missing one, so cleanup
      // that arrives late never makes a window the user detached look like
      // one to reattach.
      final current = _state.detachReason;
      if (_state.status == AcpConnectionStatus.detached &&
          current != reason &&
          (reason != AcpDetachReason.connectionLost || current == null)) {
        _update((s) => s.copyWith(detachReason: reason));
      }
      return;
    }
    // The app may end before this chat attaches again.
    if (_saveTimer != null) _save();
    _stopDetachedTurnMonitor();
    _failPendingV2Turn(const AcpConnectionClosedException());
    _liveRootExecutionState = null;
    _appliedRootExecutionState = null;
    _unpromptedTurnGeneration++;
    _copilotBridge?.reset();
    _update(
      (s) => s.copyWith(
        status: AcpConnectionStatus.detached,
        attached: false,
        detachReason: reason,
      ),
    );
    await _cancelSubscriptions();
    final closed = await _releaseLease();
    _diagnostics.info(
      'acp.session',
      'detached',
      fields: {'bridgeReleased': closed},
    );
    if (!_disposed && _manager._enforceGlobalTimelineMemoryBudget()) {
      _manager._emit();
    }
  }

  /// Closes only the local attachment and stream subscriptions while keeping
  /// this controller tracked and its capability registry recoverable across an
  /// in-place bridge replacement request.
  Future<void> _suspendForBridgeReplacement() async {
    _stopDetachedTurnMonitor();
    _failPendingV2Turn(const AcpConnectionClosedException());
    _liveRootExecutionState = null;
    _appliedRootExecutionState = null;
    _unpromptedTurnGeneration++;
    _copilotBridge?.reset();
    await _cancelSubscriptions();
    await _releaseLease();
  }

  /// Marks this controller detached while keeping its capability registry
  /// intact so reconnecting can recover the original remote bridge.
  void _markDetachedForReplacementRecovery({required AcpDetachReason reason}) {
    if (_disposed) return;
    _startedEmptyWithoutHistory = false;
    _loadedHistoryCleanly = false;
    _update(
      (s) => s.copyWith(
        status: AcpConnectionStatus.detached,
        attached: false,
        detachReason: reason,
      ),
    );
  }

  /// Restores this controller's live attachment to its original bridge after an
  /// in-place bridge replacement failed while that bridge remained alive.
  ///
  /// Returns whether the attachment was restored live with no active remote
  /// turn so the caller can drain queued prompts after ending replacement mode.
  Future<bool> _restoreAfterFailedBridgeReplacement({
    required MonkeyMuxAcpBridgeMetadata remoteBridge,
    required AcpConnectionStatus priorStatus,
    required AcpSessionError? priorError,
    required AcpClientCapabilityService? priorCapabilityService,
    required AcpInitializeResult? priorInitialization,
  }) async {
    _startedEmptyWithoutHistory = false;
    _loadedHistoryCleanly = false;
    _stopDetachedTurnMonitor();
    await _cancelSubscriptions();
    await _releaseLease();
    if (_disposed || _manager._disposed) {
      return false;
    }

    final hostId = _key.hostId;
    final providerId = _key.providerId;
    final bridgeId = _key.bridgeId;
    final bridgeKey = AcpBridgeKey(
      host: AcpHostKey(hostId),
      bridgeId: bridgeId,
    );
    final usableCapabilityService =
        priorCapabilityService != null && !priorCapabilityService.isClosed
        ? priorCapabilityService
        : null;

    try {
      final existing = _manager._attachments[bridgeKey.value];
      final _BridgeAttachment target;
      if (existing != null && !existing.isTerminated) {
        target = existing;
      } else {
        if (existing != null) {
          _manager._attachments.remove(bridgeKey.value);
          if (usableCapabilityService == null) {
            await existing.forceClose();
          }
        }
        if (_disposed || _manager._disposed) {
          return false;
        }
        target = _BridgeAttachment(
          bridgeKey: bridgeKey,
          providerId: providerId,
          session: _manager._connector.connect(
            hostId: hostId,
            bridgeId: bridgeId,
            providerId: providerId,
            lastAcknowledgedSequence: _lastAcknowledgedBridgeSequence,
          ),
          capabilityServiceFactory: _manager._capabilityServiceFactory(
            hostId: hostId,
            cwd: _cwd,
            permissionPolicy: _permissionPolicy,
            existingRegistry: usableCapabilityService?.registry,
          ),
          clock: _clock,
          initialization: priorInitialization,
          capabilityService: usableCapabilityService,
          diagnostics: _diagnostics,
        );
        _manager._attachments[bridgeKey.value] = target;
      }
      _acquireLease(target);
      _syncPermissionPolicies();
      _syncAllowedRoots();
      _subscribeTransport();
      _subscribeSessionNotifications();
      final init = await attachment.ensureInitialized();
      await attachment.waitForReplay();
      if (_disposed || _manager._disposed) {
        return false;
      }
      if (!_holdsAttachment || isHeldElsewhere || attachment.isTerminated) {
        return false;
      }
      if (_manager._appLocked) {
        await detach(AcpDetachReason.authLock);
        return false;
      }
      unawaited(_configureHandoff());
      unawaited(attachment.authStatus.refresh());
      _syncPermissionPolicies();
      _syncAllowedRoots();
      _subscribeCapabilityRequests();
      final remoteTurnRunning = remoteBridge.inFlightTurnCount > 0;
      if (remoteTurnRunning) _activeTurnToken++;
      _reseedActiveModelFromRemote = true;
      final restoredStatus =
          priorStatus == AcpConnectionStatus.authenticationRequired
          ? AcpConnectionStatus.authenticationRequired
          : AcpConnectionStatus.ready;
      _update(
        (s) => s.copyWith(
          initialization: init,
          status:
              s.status == AcpConnectionStatus.reconnecting ||
                  s.status == AcpConnectionStatus.providerExited ||
                  s.status == AcpConnectionStatus.failed ||
                  s.status == AcpConnectionStatus.closed
              ? s.status
              : restoredStatus,
          attached: true,
          promptStatus: remoteTurnRunning
              ? AcpPromptStatus.streaming
              : AcpPromptStatus.idle,
          activeTurnToken: remoteTurnRunning
              ? _activeTurnToken
              : s.activeTurnToken,
          error: restoredStatus == AcpConnectionStatus.authenticationRequired
              ? priorError
              : null,
          clearError:
              restoredStatus != AcpConnectionStatus.authenticationRequired,
          clearDetachReason: true,
        ),
      );
      _syncBackgroundWork();
      if (remoteTurnRunning) {
        final hinted = _turnEndHinted;
        _startDetachedTurnMonitor();
        if (hinted) _onTurnEndHint();
        return false;
      }
      _turnEndHinted = false;
      return _state.status == AcpConnectionStatus.ready;
    } on Object catch (error) {
      _diagnostics.warning(
        'acp.session',
        'restart_restore_attachment_failed',
        fields: {'hostId': hostId, 'errorType': error.runtimeType},
      );
      _stopDetachedTurnMonitor();
      await _cancelSubscriptions();
      final heldElsewhere = isHeldElsewhere;
      final providerExited =
          _state.status == AcpConnectionStatus.providerExited;
      await _releaseLease(permanent: heldElsewhere || providerExited);
      if (!heldElsewhere && !providerExited && !_disposed) {
        _markDetachedForReplacementRecovery(
          reason: _manager._appLocked
              ? AcpDetachReason.authLock
              : AcpDetachReason.connectionLost,
        );
      }
      return false;
    }
  }

  /// Re-attaches a detached session and resumes/loads it.
  ///
  /// Replaces a terminally failed or closed attachment with a fresh one,
  /// cancels any stale subscriptions before resubscribing, balances the
  /// attachment lease, and surfaces failures as a typed [_LaunchException]
  /// after recording safe error state — it never throws a raw error.
  ///
  /// A [background] reattach paces the transport it opens; see
  /// [_BackgroundAttach].
  Future<void> reconnect({
    required MonkeyMuxAcpBridgeMetadata remoteBridge,
    bool Function()? cancelled,
    AcpAuthenticationChooser? chooseAuthentication,
    _BackgroundAttach? background,
  }) async {
    final wasDetached = _state.status == AcpConnectionStatus.detached;
    final priorReason = _state.detachReason;
    _stopDetachedTurnMonitor();
    // Captured before this controller's own lease is released: a solo
    // (non-forked) session's soft detach closes its bridge attachment, which
    // only *stops routing* new server requests locally (see
    // `_BridgeAttachment._performClose`) — it never cancels the capability
    // service's registry. Carrying that same registry into the replacement
    // attachment below preserves any still-pending permission/write
    // decisions across the detach instead of silently discarding them in
    // favor of a fresh, empty registry.
    final priorCapabilityService = wasDetached
        ? attachment.capabilityService
        : null;
    final priorRegistry = priorCapabilityService?.registry;
    final priorInitialization =
        attachment.initialization ?? _state.initialization;

    // Discard any stale subscriptions and lease left over from a previous
    // (possibly failed) attempt so retries start clean and balanced.
    await _cancelSubscriptions();
    await _releaseLease();
    // Disposed while the old transport closed: open nothing it cannot clean.
    if (_manager._disposed) throw const AcpConnectionClosedException();
    if (cancelled?.call() == true) return;

    final hostId = _key.hostId;
    final providerId = _key.providerId;
    final bridgeId = _key.bridgeId;
    final sessionId = _key.acpSessionId;
    final bridgeKey = AcpBridgeKey(
      host: AcpHostKey(hostId),
      bridgeId: bridgeId,
    );

    final existing = _manager._attachments[bridgeKey.value];
    final _BridgeAttachment target;
    if (existing != null && !existing.isTerminated) {
      target = existing;
      // Another session here kept or reopened this connection. What it
      // delivered while this one was detached does not come again.
      if (existing.lastDeliveredSequence != _lastAcknowledgedBridgeSequence) {
        _noteHistoryGap();
      }
    } else {
      if (existing != null) {
        _manager._attachments.remove(bridgeKey.value);
        if (priorCapabilityService == null) {
          await existing.forceClose();
        }
      }
      if (_manager._disposed) throw const AcpConnectionClosedException();
      if (cancelled?.call() == true) return;
      if (_reopensFromTail) _beginReopen();
      target = _BridgeAttachment(
        bridgeKey: bridgeKey,
        providerId: providerId,
        session: _manager._connector.connect(
          hostId: hostId,
          bridgeId: bridgeId,
          providerId: providerId,
          lastAcknowledgedSequence: _lastAcknowledgedBridgeSequence,
        ),
        capabilityServiceFactory: _manager._capabilityServiceFactory(
          hostId: hostId,
          cwd: _cwd,
          permissionPolicy: _permissionPolicy,
          existingRegistry: priorRegistry,
        ),
        clock: _clock,
        initialization: priorInitialization,
        capabilityService: priorCapabilityService,
      );
      _manager._attachments[bridgeKey.value] = target;
    }
    _acquireLease(target);
    _openedAttachment = identical(existing, target) ? null : target;
    _openedBlank =
        _timelineBuilder.isEmpty && !_timelineBuilder.snapshot().overflowed;
    _syncPermissionPolicies();
    _syncAllowedRoots();
    // Only a transport this reattach opened is paced; a shared one carries
    // sessions the user may be watching.
    setBackgroundIngest(
      background:
          background != null &&
          !identical(existing, target) &&
          background.pace(() => setBackgroundIngest(background: false)),
    );

    _setupStatus = AcpConnectionStatus.connecting;
    _update(
      (s) => s.copyWith(
        status: AcpConnectionStatus.connecting,
        attached: true,
        clearError: true,
      ),
    );
    if (_historyReplayPublicationHeld) _publishConnectionStatusDuringReplay();
    _reseedActiveModelFromRemote = true;
    final requireLoad =
        background?.userInitiated == true &&
        !remoteBridge.reportsSession(sessionId);
    var detachedTurnRunning =
        (wasDetached || background?.userInitiated == true) &&
        !requireLoad &&
        (background?.userInitiated == true
            ? remoteBridge.hasTurnInFlightFor(sessionId)
            : remoteBridge.inFlightTurnCount > 0);
    _joiningTurn = detachedTurnRunning;
    try {
      _subscribeTransport();
      _subscribeSessionNotifications();
      final init = await attachment.ensureInitialized();
      // A chat that has its conversation is sent what it missed. That comes
      // before the setup, which holds back the prompts among it until the
      // end. An agent initialized earlier is not waited for above.
      if (!_needsInitialHistory) {
        await attachment.waitForReplay();
        // Shown now, and not after the setup, which can wait for the agent.
        await _caughtUp;
      }
      if (_savedChat != null) {
        // The bridge may have started anew or taken a prompt since it was
        // looked up.
        if (_leavesSavedChat()) throw const _OutdatedCopyException();
        detachedTurnRunning |= !requireLoad && _turnRanAtAttach;
      } else if (_openedAttachment != null && _reopensFromTail) {
        // The bridge no longer had all that this chat missed.
        throw const _OutdatedCopyException();
      }
      _update((s) => s.copyWith(initialization: init));
      unawaited(_configureHandoff());
      unawaited(attachment.authStatus.refresh());
      _syncPermissionPolicies();
      _syncAllowedRoots();
      _subscribeCapabilityRequests();
      if (requireLoad &&
          !init.agentCapabilities.loadSession &&
          !init.agentCapabilities.session.resume) {
        throw const AcpUnsupportedCapabilityException('session/load');
      }
      _historyRestoreUnavailable = false;
      _startedEmptyWithoutHistory = false;
      _loadedHistoryCleanly = false;
      if (!detachedTurnRunning) {
        _holdHistoryReplayPublication();
        try {
          await _establishSessionWithSignIn(
            sessionId,
            init,
            chooseAuthentication,
            liveBridge: remoteBridge,
            cancelled: cancelled,
            mustLoad: requireLoad,
          );
          detachedTurnRunning = _joinedRunningTurn;
          await _drainHistoryReplayNotifications();
          _applyHistoryUnavailableWarningIfNeeded();
          if (_loadedHistoryCleanly &&
              !_historyRestoreUnavailable &&
              !_hadConfirmedHistory &&
              !_hadCompletedTurn &&
              !_hadPromptSubmission &&
              _timelineBuilder.snapshot().isEmpty &&
              !_timelineBuilder.snapshot().overflowed) {
            _startedEmptyWithoutHistory = true;
          }
        } finally {
          _finishHistoryReplayPublication();
        }
      } else {
        await _joinRunningTurn(cancelled);
      }
      _finishReopen();
      // It can also turn out while the setup waits for the replay.
      if (_leavesSavedChat()) throw const _OutdatedCopyException();
      _savedChat = null;
      _tailFallsShort = false;
      _setupStatus = null;
      if (cancelled?.call() == true ||
          (background != null &&
              background.userInitiated &&
              (!await background.confirm() || _manager._appLocked))) {
        await detach(
          _manager._appLocked
              ? AcpDetachReason.authLock
              : priorReason ?? AcpDetachReason.connectionLost,
        );
        return;
      }
      if (detachedTurnRunning) _activeTurnToken++;
      _update((s) {
        final promoted =
            s.status == AcpConnectionStatus.connecting ||
            s.status == AcpConnectionStatus.initializing;
        return s.copyWith(
          status: promoted ? AcpConnectionStatus.ready : s.status,
          // A prompt from another device may have arrived during setup.
          promptStatus: detachedTurnRunning || _detachedTurnInFlight
              ? AcpPromptStatus.streaming
              : AcpPromptStatus.idle,
          activeTurnToken: detachedTurnRunning
              ? _activeTurnToken
              : s.activeTurnToken,
          clearError: promoted,
          clearDetachReason: promoted,
        );
      }, fromRemoteBaseline: !detachedTurnRunning);
      if (_backgroundIngest) setBackgroundIngest(background: false);
      _showHeldPromptsAndMonitor(turnRunning: detachedTurnRunning);
      if (!detachedTurnRunning) unawaited(_drainPromptQueue());
      _manager._telemetry.reconnectOutcome(succeeded: true);
    } on Object catch (error) {
      _backgroundIngest = false;
      if (cancelled?.call() == true) {
        await detach(
          _manager._appLocked
              ? AcpDetachReason.authLock
              : priorReason ?? AcpDetachReason.connectionLost,
        );
        return;
      }
      final tailFellShort = _tailFallsShort && _beforeReopen != null;
      if (_copyOutdated || tailFellShort || error is _OutdatedCopyException) {
        _diagnostics.info(
          'acp.session',
          _copyOutdated
              ? 'saved_chat_outdated'
              : tailFellShort
              ? 'reopen_tail_too_short'
              : 'reattach_found_gap',
        );
        await detach(priorReason ?? AcpDetachReason.connectionLost);
        throw const _OutdatedCopyException();
      }
      final mapped = error is _LaunchException
          ? error.error
          : _mapClientError(error);
      // Finding the input held by another device is not a failure; the
      // transport state already made this session read-only.
      final heldElsewhere = isHeldElsewhere;
      if (!heldElsewhere) {
        _update(
          (s) => s.copyWith(
            status: AcpConnectionStatus.failed,
            attached: false,
            error: mapped,
          ),
        );
      }
      _stopDetachedTurnMonitor();
      await _cancelSubscriptions();
      await _releaseLease(permanent: heldElsewhere);
      if (!heldElsewhere) {
        _manager._telemetry.reconnectOutcome(
          succeeded: false,
          failureCategory: mapped.kind.name,
        );
      }
      throw _LaunchException(
        _key,
        mapped,
        terminalAuthentication: error is _LaunchException
            ? error.terminalAuthentication
            : null,
      );
    } finally {
      _setupStatus = null;
      // The handshake can end after the setup that ran alongside it, and
      // report only then that the bridge no longer had everything.
      _fillHistoryGap();
    }
  }

  /// Waits for a turn this client did not start to end. With [refreshSetup]
  /// the session's setup is read again afterwards, for a turn that ran while
  /// this client was not attached to see it. With [checkNow] the first check
  /// is not put off, for when no turn is known to run.
  void _startDetachedTurnMonitor({
    bool refreshSetup = true,
    bool checkNow = false,
  }) {
    // Steers and prompts that extend a busy spell do not renew the limit.
    if (!_detachedTurnInFlight) _hintedTurnChecks = 0;
    _stopDetachedTurnMonitor();
    _detachedTurnInFlight = true;
    _detachedTurnObservedIdle = false;
    _detachedTurnRefreshesSetup =
        refreshSetup || (_historyGapFillable && !_historyGapTried);
    final generation = _detachedTurnMonitorGeneration;
    if (checkNow) {
      unawaited(_pollDetachedTurnStatus(generation));
    } else {
      _scheduleDetachedTurnStatusPoll(generation);
    }
  }

  /// Whether this copy of the conversation has a gap that a load can still
  /// fill, and none is running. Session setup loads the history itself.
  bool get _historyGapOpen =>
      _historyGapFillable &&
      !_historyGapTried &&
      _historyLoadDone == null &&
      !_disposed &&
      _setupStatus == null &&
      _holdsAttachment &&
      _state.attached &&
      (attachment.initialization?.agentCapabilities.loadSession ?? false);

  /// Loads the conversation again when this copy of it has a gap.
  ///
  /// The monitor does it once no turn runs, and holds queued prompts until
  /// then. While this client's own prompt runs nothing starts, for that turn
  /// could not end under the monitor; its end calls this again.
  void _fillHistoryGap() {
    if (!_historyGapOpen || _promptActive) return;
    if (_detachedTurnInFlight) {
      _detachedTurnRefreshesSetup = true;
    } else {
      // At once: until the first check a prompt would go to the bridge, which
      // sends it ahead of the load.
      _startDetachedTurnMonitor(checkNow: true);
    }
  }

  /// Ends a setup: shows the prompts it held back, and with [turnRunning]
  /// monitors the turn it joined. What hinted during it that the turn is over
  /// brings the first check forward.
  void _showHeldPromptsAndMonitor({required bool turnRunning}) {
    // Showing a prompt drops the hint, unless that prompt was answered.
    _showHeldRemotePrompts();
    var hinted = _turnEndHinted;
    if (turnRunning) {
      // A replayed prompt may have started the monitor already. Starting it
      // again drops the answer to its check, so that is made again.
      if (_detachedTurnInFlight && _detachedTurnStatusTimer == null) {
        hinted = true;
      }
      _startDetachedTurnMonitor();
    }
    _turnEndHinted = false;
    if (hinted && _detachedTurnInFlight) _onTurnEndHint();
  }

  /// The agent answered a request this client has none of open. It may be the
  /// prompt of the turn the monitor waits for.
  void _onUnclaimedResponse(AcpJsonMap response) {
    final endsTurn = switch (response) {
      {'error': Map<Object?, Object?>()} => true,
      {'result': {'stopReason': Object()}} => true,
      _ => false,
    };
    if (endsTurn) _onAnswerTo(response['id']);
  }

  /// The prompt that [requestId] carried has ended, and the turn the monitor
  /// waits for with it, unless that is known to be another.
  void _onAnswerTo(Object? requestId) {
    final requests = _detachedTurnRequests;
    if (requests?.remove(requestId) ?? false) {
      _onTurnEndHint();
      return;
    }
    if (requestId != null) {
      if (_answeredRequests.length >= _maxDetachedTurnRequests) {
        _answeredRequests.remove(_answeredRequests.first);
      }
      _answeredRequests.add(requestId);
    }
    if (requests == null) _onTurnEndHint();
  }

  /// Asks the bridge now, not at the next poll, whether the turn the monitor
  /// waits for has ended. Only the bridge's answer ends it: the hint may be
  /// about a turn of another chat, or an earlier one.
  void _onTurnEndHint() {
    if (_disposed || !_holdsAttachment) return;
    // Without a monitor, a setup or a question to the bridge may be about to
    // start one on what was known before this. With one, the answer to a check
    // under way may be from before the turn ended: another check follows it.
    _turnEndHinted = true;
    if (_detachedTurnStatusTimer != null) {
      _checkHintedTurn(_detachedTurnMonitorGeneration);
    }
  }

  /// Checks for a hint that no check has followed yet, and reports whether it
  /// did. After a few that found the turn still running, hints wait for the
  /// next poll, so that no agent or device can cause a stream of checks.
  bool _checkHintedTurn(int generation) {
    if (!_turnEndHinted || _hintedTurnChecks >= _maxHintedTurnChecks) {
      return false;
    }
    _hintedTurnChecks++;
    _detachedTurnStatusTimer?.cancel();
    _detachedTurnStatusTimer = null;
    unawaited(_pollDetachedTurnStatus(generation, fromHint: true));
    return true;
  }

  void _scheduleDetachedTurnStatusPoll(int generation) {
    if (_disposed ||
        generation != _detachedTurnMonitorGeneration ||
        !_holdsAttachment ||
        !_state.attached) {
      return;
    }
    if (_checkHintedTurn(generation)) return;
    _detachedTurnStatusTimer?.cancel();
    _detachedTurnStatusTimer = EngagementTimer(
      interval: _detachedTurnPollInterval,
      away: _detachedTurnPollInterval * 5,
      onTick: () {
        // The next poll waits for this one's answer.
        _detachedTurnStatusTimer?.cancel();
        _detachedTurnStatusTimer = null;
        _hintedTurnChecks = 0;
        unawaited(_pollDetachedTurnStatus(generation));
      },
    );
  }

  Future<void> _pollDetachedTurnStatus(
    int generation, {
    bool fromHint = false,
  }) async {
    if (_disposed ||
        generation != _detachedTurnMonitorGeneration ||
        !_holdsAttachment ||
        !_state.attached) {
      return;
    }
    // The bridge could send a prompt it is handed now between its answer and
    // the load. While a turn runs it still takes them, so that they are sent
    // even when this device goes away.
    final hold = _detachedTurnRefreshesSetup ? _holdSharing() : null;
    _turnEndHinted = false;
    try {
      final status = await attachment.readStatus(fresh: true);
      if (_disposed || generation != _detachedTurnMonitorGeneration) return;
      // Another chat on this bridge may be busy; that is not this one's.
      if (status.hasTurnInFlightFor(_key.acpSessionId)) {
        _scheduleDetachedTurnStatusPoll(generation);
        return;
      }
      if (_promptActive) {
        _stopDetachedTurnMonitor(keepPendingSetupRefresh: true);
        return;
      }
      if (_detachedTurnRefreshesSetup && hold == null) {
        // The gap was found during this check, and the bridge may have been
        // handed a prompt since. Check again with prompts held here.
        unawaited(_pollDetachedTurnStatus(generation, fromHint: fromHint));
        return;
      }
      final init = attachment.initialization;
      if (init != null && _detachedTurnRefreshesSetup) {
        await _refreshDetachedSetup(init, protectLiveReply: fromHint);
      }
      if (_disposed) return;
      if (generation != _detachedTurnMonitorGeneration) {
        // Something else ended the turn during the load, which kept the
        // queue waiting.
        _releaseSharing(hold);
        unawaited(_drainPromptQueue());
        return;
      }
      _stopDetachedTurnMonitor();
      // A setup under way may still take the turn to run.
      _turnEndHinted = _setupStatus != null;
      // Only now: a prompt that can go to the agent at once is sent from here.
      _releaseSharing(hold);
      _hadCompletedTurn = true;
      _backgroundWork.endAgentTurn();
      _update(
        (s) => s.copyWith(
          backgroundWork: _effectiveBackgroundWork(),
          promptStatus: AcpPromptStatus.idle,
          lastActivityAt: _clock(),
        ),
      );
      _scheduleRecentPersistence();
      _diagnostics.info(
        'acp.session',
        'detached_turn_complete',
        fields: {'queuedPromptCount': _promptQueue.length},
      );
      unawaited(_drainPromptQueue());
    } on Object catch (error) {
      _diagnostics.debug(
        'acp.session',
        'detached_turn_status_retry',
        fields: {'errorType': error.runtimeType},
      );
      if (_disposed || generation != _detachedTurnMonitorGeneration) return;
      // Asking again at once would most likely fail as well.
      _turnEndHinted = false;
      _scheduleDetachedTurnStatusPoll(generation);
    } finally {
      _releaseSharing(hold);
    }
  }

  Object _holdSharing() => _sharingHold = Object();

  /// Hands over the prompts that waited for [hold], unless a later one
  /// replaced it.
  void _releaseSharing(Object? hold) {
    if (hold == null || !identical(_sharingHold, hold)) return;
    _sharingHold = null;
    _shareWaitingPrompts();
  }

  /// Reads the session's setup again after a turn, with its history where
  /// that is still to load.
  Future<void> _refreshDetachedSetup(
    AcpInitializeResult init, {
    bool protectLiveReply = false,
  }) async {
    final epoch = _listeningEpoch;
    // What ran as this chat attached has ended. Its last updates can still
    // wait to be shown together with others.
    _flushPendingSessionUpdates();
    _watchesForReplay = false;
    try {
      await _establishSession(
        _key.acpSessionId,
        init,
        liveBeforeRefresh: protectLiveReply
            ? _timelineBuilder.snapshot()
            : null,
        cancelled: () => epoch != _listeningEpoch,
      );
    } on Object catch (error) {
      // The remote turn is already complete and the session is usable.
      // Missing setup controls are preferable to disrupting or failing it.
      _diagnostics.debug(
        'acp.session',
        'detached_setup_refresh_failed',
        fields: {'errorType': error.runtimeType},
      );
      // Also when it failed before the load: another try would do the same.
      if (epoch == _listeningEpoch) _historyGapTried = true;
    } finally {
      // Whatever came of it, the user can ask again.
      if (epoch == _listeningEpoch) _forgetEarlierMessagesRequest();
    }
  }

  void _stopDetachedTurnMonitor({bool keepPendingSetupRefresh = false}) {
    _detachedTurnInFlight = false;
    _detachedTurnObservedIdle = false;
    if (!keepPendingSetupRefresh) {
      _detachedTurnRefreshesSetup = false;
    }
    _detachedTurnMonitorGeneration++;
    // A hint about this turn says nothing of the next.
    _turnEndHinted = false;
    _detachedTurnRequests = null;
    _detachedTurnStatusTimer?.cancel();
    _detachedTurnStatusTimer = null;
    if (_detachedTurnIdleCompleter case final idle? when !idle.isCompleted) {
      idle.complete();
    }
    _detachedTurnIdleCompleter = null;
  }

  Future<void> _refreshDetachedSetupIfPending(
    _BridgeAttachment promptAttachment,
  ) async {
    if (!_detachedTurnRefreshesSetup ||
        _disposed ||
        _pendingV2SteerTurn != null ||
        _state.steeringMessageId != null ||
        !identical(attachment, promptAttachment) ||
        !_holdsAttachment ||
        !_state.attached ||
        _state.status != AcpConnectionStatus.ready) {
      return;
    }
    _detachedTurnRefreshesSetup = false;
    final init = promptAttachment.initialization;
    if (init == null) return;
    final hold = _holdSharing();
    try {
      await _refreshDetachedSetup(init);
    } finally {
      _releaseSharing(hold);
    }
  }

  AcpConnectionStatus _connectedStatusFor(AcpSessionState state) =>
      state.pendingAuthentication
      ? AcpConnectionStatus.authenticationRequired
      : _setupStatus ??
            (_key.acpSessionId.isEmpty
                ? AcpConnectionStatus.initializing
                : AcpConnectionStatus.ready);

  bool retryReconnect({bool resetAttempts = false}) {
    if (_disposed || !_holdsAttachment) return false;
    if (_state.status != AcpConnectionStatus.reconnecting) return false;
    if (attachment.isTerminated) return false;
    if (attachment.isTransportConnected) {
      final recoveredStatus = _connectedStatusFor(_state);
      _update((s) {
        if (s.status != AcpConnectionStatus.reconnecting) return s;
        return s.copyWith(
          status: recoveredStatus,
          transportState:
              s.transportState?.status == MonkeyMuxAcpTransportStatus.connected
              ? s.transportState
              : MonkeyMuxAcpTransportState(
                  status: MonkeyMuxAcpTransportStatus.connected,
                  bridgeId: _key.bridgeId,
                  lastDeliveredSequence: attachment.lastDeliveredSequence,
                ),
        );
      });
      if (recoveredStatus == AcpConnectionStatus.ready) {
        unawaited(_drainPromptQueue());
      }
      if (_historyReplayPublicationHeld) {
        _publishConnectionStatusDuringReplay();
      }
      return true;
    }
    return attachment.reconnectNow(resetAttempts: resetAttempts);
  }

  void _onTransportState(MonkeyMuxAcpTransportState transportState) {
    final connected =
        transportState.status == MonkeyMuxAcpTransportStatus.connected;
    final reconnected = connected && !_queueTransportConnected;
    _queueTransportConnected = connected;
    if (!connected && _historyLoadDone != null) _loadLostConnection = true;
    if (!connected) _endCatchUp();
    if (reconnected) {
      _caughtUp = _showMissedAtOnce();
      // An agent that refused to load the history may do so by now. On the
      // first connection the setup is still to ask.
      if (_hadTransportConnect) _historyGapTried = false;
      final shouldConfigureHandoff =
          _hadTransportConnect ||
          _handoffConfigDeferredUntilConnect ||
          _handoffRetryTimer != null;
      _hadTransportConnect = true;
      _reseedActiveModelFromRemote = true;
      // The bridge may not have read what was last written to the
      // connection this one replaces.
      scheduleMicrotask(() {
        if (_disposed || !_queueTransportConnected) return;
        _fillHistoryGap();
        if (shouldConfigureHandoff) {
          unawaited(
            _configureHandoff().whenComplete(() {
              if (_disposed || !_queueTransportConnected) return;
              unawaited(
                _awaitLatestHandoffConfig().whenComplete(() {
                  if (_disposed || !_queueTransportConnected) return;
                  _resendQueueOps();
                  unawaited(_drainPromptQueue());
                }),
              );
            }),
          );
          return;
        }
        _resendQueueOps();
        unawaited(_drainPromptQueue());
      });
    }
    _update((s) {
      var next = s.copyWith(transportState: transportState);
      switch (transportState.status) {
        case MonkeyMuxAcpTransportStatus.connecting:
          break;
        case MonkeyMuxAcpTransportStatus.connected:
          if (s.status == AcpConnectionStatus.reconnecting) {
            // Transport recovery does not authenticate the agent. Preserve
            // the sign-in requirement or active setup state before marking the
            // session ready and retrying queued input.
            next = next.copyWith(status: _connectedStatusFor(s));
          }
        case MonkeyMuxAcpTransportStatus.reconnecting:
          if (s.attached) {
            next = next.copyWith(status: AcpConnectionStatus.reconnecting);
          }
        case MonkeyMuxAcpTransportStatus.providerExited:
          attachment.markTerminated();
          next = next.copyWith(
            status: AcpConnectionStatus.providerExited,
            attached: false,
            error: const AcpSessionError(
              kind: AcpSessionErrorKind.providerExited,
              message: 'The remote agent process exited.',
            ),
          );
          _manager._telemetry.sessionEnded(reason: 'provider_exited');
        case MonkeyMuxAcpTransportStatus.failed:
          attachment.markTerminated();
          next = next.copyWith(
            status: AcpConnectionStatus.failed,
            error: const AcpSessionError(
              kind: AcpSessionErrorKind.transport,
              message: 'The agent connection failed.',
            ),
          );
          _manager._telemetry.sessionEnded(reason: 'transport_failed');
        case MonkeyMuxAcpTransportStatus.closed:
          if (s.status != AcpConnectionStatus.detached) {
            next = next.copyWith(status: AcpConnectionStatus.closed);
          }
        case MonkeyMuxAcpTransportStatus.heldElsewhere:
          // Read-only until the user takes over. Requests awaiting a decision
          // now belong to the device holding the input.
          _startedEmptyWithoutHistory = false;
          _loadedHistoryCleanly = false;
          attachment.markTerminated();
          next = next.copyWith(
            status: AcpConnectionStatus.detached,
            attached: false,
            promptStatus: AcpPromptStatus.idle,
            pendingPermissions: const <AcpPendingPermission>[],
            pendingWrites: const <AcpPendingWrite>[],
            pendingElicitations: const <AcpSessionElicitation>[],
            awaitingElicitations: const <AcpAwaitingElicitation>[],
            clearError: true,
          );
      }
      return next;
    });
    if (_historyReplayPublicationHeld) {
      _publishConnectionStatusDuringReplay();
    }
    switch (transportState.status) {
      case MonkeyMuxAcpTransportStatus.heldElsewhere:
        _returnQueuedPromptsHeldElsewhere();
        unawaited(_cleanUpAfterTerminalTransport());
      case MonkeyMuxAcpTransportStatus.providerExited:
      case MonkeyMuxAcpTransportStatus.failed:
      case MonkeyMuxAcpTransportStatus.closed:
        // The transport is confirmed gone (not merely reconnecting): release
        // local subscriptions and the attachment lease so terminals and
        // stream listeners never leak. This never stops an unrelated bridge:
        // it only releases this controller's own lease, and the shared
        // attachment only closes once every session leasing it has done so.
        unawaited(_cleanUpAfterTerminalTransport());
      case MonkeyMuxAcpTransportStatus.connecting:
      case MonkeyMuxAcpTransportStatus.connected:
      case MonkeyMuxAcpTransportStatus.reconnecting:
        break;
    }
  }

  Future<void> _cleanUpAfterTerminalTransport() async {
    _stopDetachedTurnMonitor();
    await _cancelSubscriptions();
    // A lost lease is final for this attachment too: taking over opens a new
    // one, so its terminals and request registry are released here.
    await _releaseLease(
      permanent:
          _state.status == AcpConnectionStatus.providerExited ||
          isHeldElsewhere,
    );
  }

  /// Ends a dispatched prompt after another device took the input. One the
  /// agent received keeps its transcript entry, since its turn continues on
  /// the other device; any other prompt goes back to the composer. One that
  /// [neverSent] did not reach the transport, so it cannot have run.
  void _completeHeldElsewherePrompt(
    _QueuedAcpPrompt queued,
    _BridgeAttachment promptAttachment, {
    bool neverSent = false,
    Object? requestId,
  }) {
    final delivery = neverSent
        ? AcpInputDelivery.notSent
        : promptAttachment.promptDelivery(
            _key.acpSessionId,
            requestId: requestId,
          );
    if (delivery != AcpInputDelivery.delivered) {
      final timeline = _timelineBuilder.removeLocalUserPrompt(
        queued.localMessageId,
      );
      _update((s) => s.copyWith(timeline: timeline));
    }
    if (!queued.completer.isCompleted) {
      queued.completer.completeError(
        AcpInputHeldElsewhereException(delivery: delivery),
      );
    }
  }

  /// Hands prompts that never left this device back to the composer, since
  /// the device no longer holds the input.
  void _returnQueuedPromptsHeldElsewhere() {
    if (_promptQueue.isEmpty) return;
    // What waits in the bridge's queue stays there, and the bridge sends
    // it.
    final stays = _promptQueue
        .where((p) => p.inBridgeQueue)
        .toList(growable: false);
    final returned = _promptQueue
        .where(
          (p) =>
              !p.inBridgeQueue && p.localMessageId != _state.steeringMessageId,
        )
        .toList(growable: false);
    _promptQueue.clear();
    _queuedPromptBytes = 0;
    for (final queued in [...returned, ...stays]) {
      _timelineBuilder.removeLocalUserPrompt(queued.localMessageId);
    }
    for (final queued in stays) {
      if (!queued.completer.isCompleted) {
        queued.completer.completeError(const AcpPromptStaysQueuedException());
      }
    }
    _update(
      (s) => s.copyWith(
        timeline: _timelineBuilder.snapshot(),
        clearEditingQueuedMessageId: true,
      ),
    );
    for (final queued in returned) {
      if (!queued.completer.isCompleted) {
        queued.completer.completeError(
          const AcpInputHeldElsewhereException(
            delivery: AcpInputDelivery.notSent,
          ),
        );
      }
    }
  }

  void _onTransportError(MonkeyMuxAcpBridgeException error) {
    // While a turn runs the agent cannot send the conversation again, and
    // opened afresh the chat could show only the end of it. The copy goes on
    // after a gap then, like any other chat, until the turn has ended.
    if (_savedChat != null &&
        ((error.kind == MonkeyMuxAcpBridgeErrorKind.replayOverflow &&
                !_joiningTurn &&
                !_turnRanAtAttach) ||
            error.kind == MonkeyMuxAcpBridgeErrorKind.sequenceGap)) {
      _copyOutdated = true;
      return;
    }
    // A replay-buffer overflow is a non-fatal warning: older history could
    // not be replayed, but the session remains usable. Preserve it in `warning`,
    // distinct from a fatal `error`, and never change connection status.
    if (error.kind == MonkeyMuxAcpBridgeErrorKind.replayOverflow) {
      _update(
        (s) => s.copyWith(
          warning: AcpSessionError(
            kind: AcpSessionErrorKind.replayOverflow,
            message: _isLongConversation
                ? 'Some messages are missing here. You can continue, and load '
                      'earlier messages to bring them back.'
                : 'Some earlier history exceeds the session replay buffer. '
                      'You can continue, but the missing portion cannot be '
                      'restored in this view.',
          ),
        ),
      );
      _diagnostics.info(
        'acp.session',
        'replay_overflow',
        fields: {'attached': _state.attached},
      );
      _noteHistoryGap();
      _historyGapTried = false;
      if (_loadLostConnection) _loadMissedOutput = true;
      _fillHistoryGap();
      return;
    }
    final kind = switch (error.kind) {
      MonkeyMuxAcpBridgeErrorKind.keychainLocked =>
        AcpSessionErrorKind.keychainLocked,
      MonkeyMuxAcpBridgeErrorKind.providerExited ||
      MonkeyMuxAcpBridgeErrorKind.providerUnavailable =>
        AcpSessionErrorKind.providerExited,
      MonkeyMuxAcpBridgeErrorKind.helperUnavailable ||
      MonkeyMuxAcpBridgeErrorKind.helperProcess ||
      MonkeyMuxAcpBridgeErrorKind.unsupportedVersion =>
        AcpSessionErrorKind.bridgeUnavailable,
      _ => AcpSessionErrorKind.transport,
    };
    _update(
      (s) => s.copyWith(
        error: AcpSessionError(
          kind: kind,
          message: kind == AcpSessionErrorKind.keychainLocked
              ? 'Unlock the Mac login keychain to start this agent.'
              : 'The agent connection reported an error.',
        ),
      ),
    );
  }

  /// Takes the prompts still queued, none of which reached the agent. Their
  /// senders are answered by the caller.
  List<_QueuedAcpPrompt> _takeQueuedPrompts() {
    final taken = <_QueuedAcpPrompt>[];
    for (final queued in _promptQueue.toList()) {
      // What waits in the bridge's queue is still the bridge's to send.
      if (queued.inBridgeQueue) continue;
      _promptQueue.remove(queued);
      _queuedPromptBytes -= queued.encodedBytes;
      taken.add(queued);
    }
    if (_state.editingQueuedMessageId != null) {
      _state = _state.copyWith(clearEditingQueuedMessageId: true);
    }
    return taken;
  }

  Future<void> disposeLocal({bool permanent = true}) async {
    if (_disposed) return;
    _disposed = true;
    _handoffRetryTimer?.cancel();
    _handoffRetryTimer = null;
    _recentPersistTimer?.cancel();
    _recentPersistTimer = null;
    _saveTimer?.cancel();
    _latePictures.dispose();
    _endCatchUp();
    _backgroundWork.dispose();
    _stopDetachedTurnMonitor();
    _failPendingV2Turn(const AcpConnectionClosedException());
    _liveRootExecutionState = null;
    _appliedRootExecutionState = null;
    _unpromptedTurnGeneration++;
    _copilotBridge?.reset();
    while (_promptQueue.isNotEmpty) {
      final queued = _promptQueue.removeFirst();
      if (queued.localMessageId == _state.steeringMessageId) continue;
      if (!queued.completer.isCompleted) {
        // After a reboot the old bridge cannot confirm which prompts it
        // dispatched. Offer the composer its normal lost-turn recovery.
        if (queued.inBridgeQueue && attachment.bridgeKey != _key.bridge) {
          queued.completer.completeError(const AcpConnectionClosedException());
          continue;
        }
        queued.completer.completeError(
          // The bridge still sends what waits in its queue, unless the
          // agent is being stopped and the bridge with it.
          queued.inBridgeQueue && !permanent
              ? const AcpPromptStaysQueuedException()
              : const AcpPromptNotSentException(),
        );
      }
    }
    _queuedPromptBytes = 0;
    for (final pending in _queueOps.values) {
      if (pending.taken case final taken? when !taken.isCompleted) {
        taken.complete(false);
      }
    }
    _queueOps.clear();
    _settleBridgeTurns();
    await _cancelSubscriptions();
    // Release the local lease exactly once (a no-op if already detached).
    // Explicit stop/delete uses permanent cleanup and answers pending requests;
    // app/provider teardown uses soft cleanup so MonkeyMux keeps the remote
    // session and in-flight turn alive for the next process attachment.
    await _releaseLease(permanent: permanent);
    if (_state.status != AcpConnectionStatus.detached) {
      _state = _state.copyWith(
        status: AcpConnectionStatus.closed,
        attached: false,
        clearEditingQueuedMessageId: true,
      );
    }
  }

  void _failPendingV2Turn(Object error) {
    final pending = _pendingV2Turn;
    _pendingV2Turn = null;
    pending?.settle(_V2TurnOutcome.error(error));
    final pendingSteer = _pendingV2SteerTurn;
    _pendingV2SteerTurn = null;
    pendingSteer?.settle(_V2TurnOutcome.error(error));
  }

  Future<void> _cancelSubscriptions() async {
    _resetHandoffAttachmentState();
    _failPendingV2Turn(const AcpConnectionClosedException());
    _liveRootExecutionState = null;
    _appliedRootExecutionState = null;
    // Updates reach the queue as the transport counts them delivered, so at
    // this moment the queue holds all it counted and nothing else. Later the
    // two part: the transport still reads what it has buffered, which nobody
    // here takes in any more. The bridge sends that again after a reattach.
    // What an outdated copy left out was not taken in either.
    if (_updatesSub != null && _holdsAttachment && !_copyOutdated) {
      _lastAcknowledgedBridgeSequence = max(
        _lastAcknowledgedBridgeSequence,
        attachment.lastDeliveredSequence,
      );
    }
    _listeningEpoch++;
    _sharingHold = null;
    // A load that runs now misses the rest of its replay. What it took in
    // was counted as delivered, so the next attachment loads again.
    final abandonedLoad = _historyLoadDone;
    _forgetEarlierMessagesRequest();
    if (abandonedLoad != null) {
      _historyGap = true;
      _repeatsHistory = true;
      unawaited(_limitAbandonedLoad(abandonedLoad));
    }
    await _updatesSub?.cancel();
    await _extensionNotificationsSub?.cancel();
    await _mcpUiToolEventsSub?.cancel();
    await _hostPromptsSub?.cancel();
    _hostPromptsSub = null;
    await _peerPromptsSub?.cancel();
    _peerPromptsSub = null;
    await _peerPromptWithdrawalsSub?.cancel();
    _peerPromptWithdrawalsSub = null;
    await _sharedQueuesSub?.cancel();
    _sharedQueuesSub = null;
    await _queueRepliesSub?.cancel();
    _queueRepliesSub = null;
    await _queueDoneSub?.cancel();
    _queueDoneSub = null;
    await _unclaimedResponsesSub?.cancel();
    _unclaimedResponsesSub = null;
    await _backgroundWorkChangesSub?.cancel();
    _backgroundWorkChangesSub = null;
    await _sessionSetupsSub?.cancel();
    _sessionSetupsSub = null;
    _sessionUpdateCoalesceTimer?.cancel();
    _sessionUpdateCoalesceTimer = null;
    // One pump applies only what was queued when it started. The bridge does
    // not send the rest again. Skip repumping when already disposed so
    // teardown clears queued chunks instead of looping on an unconsumed queue.
    if (!_disposed &&
        _sessionUpdatePumpFuture == null &&
        (_pendingSessionUpdates.isNotEmpty ||
            _pendingBridgeSessionSetups.isNotEmpty)) {
      _startSessionUpdatePump();
    }
    while (_sessionUpdatePumpFuture != null) {
      await _sessionUpdatePumpFuture;
      _sessionUpdateCoalesceTimer?.cancel();
      _sessionUpdateCoalesceTimer = null;
      if (!_disposed &&
          _sessionUpdatePumpFuture == null &&
          (_pendingSessionUpdates.isNotEmpty ||
              _pendingBridgeSessionSetups.isNotEmpty)) {
        _startSessionUpdatePump();
      }
    }
    if (abandonedLoad != null) {
      // Until then the conversation stays as it was, with the tail the load
      // held back, and takes later output itself.
      _applyLoadReplayedTail();
      _loadingTimelineBuilder = null;
      _loadingChildLabels = null;
      _deferredLoadLabelFields = null;
      _historyLoadLateWrites = null;
      _onLoadReplayActivity = null;
      _discardChildrenBackInLoad();
      _finishHistoryReplayPublication();
    }
    // The next attach goes on from here, and does not bring it again.
    _takeLongTail();
    _undoReopen();
    if (_managerNotificationPending &&
        !_historyReplayPublicationHeld &&
        !_disposed) {
      _managerNotificationPending = false;
      _manager._onControllerChanged(this);
    }
    _pendingSessionUpdates.clear();
    _pendingBridgeSessionSetups.clear();
    _sessionUpdatesApplied = _sessionUpdatesEnqueued;
    _appliedRootExecutionState = null;
    await _capabilityRequestsSub?.cancel();
    await _transportSub?.cancel();
    await _transportErrorSub?.cancel();
    await _authStatusSub?.cancel();
    _authStatusSub = null;
    await _quotaSub?.cancel();
    _quotaSub = null;
    _updatesSub = null;
    _extensionNotificationsSub = null;
    _mcpUiToolEventsSub = null;
    _capabilityRequestsSub = null;
    _transportSub = null;
    _transportErrorSub = null;
  }

  void _update(
    AcpSessionState Function(AcpSessionState) transform, {
    AcpSessionKey? key,
    bool notifyManager = true,
    bool syncActiveModel = true,
    bool fromRemoteBaseline = false,
  }) {
    final previousStatus = _state.status;
    final previousPromptStatus = _state.promptStatus;
    final previousError = _state.error;
    final previousNeedsAuth =
        _state.status == AcpConnectionStatus.authenticationRequired ||
        (_state.error?.kind.requiresAuthentication ?? false);
    _state = transform(_state);
    if (_state.status == AcpConnectionStatus.ready &&
        previousStatus != AcpConnectionStatus.ready) {
      _latePictures.attached();
    }
    final isUrgentTransition =
        (_state.promptStatus == AcpPromptStatus.idle &&
            previousPromptStatus != AcpPromptStatus.idle) ||
        (_state.error != null && _state.error != previousError) ||
        (_state.status != previousStatus &&
            _state.status != AcpConnectionStatus.detached);
    if (isUrgentTransition &&
        (_sessionUpdateCoalesceTimer != null ||
            _pendingSessionUpdates.isNotEmpty) &&
        !_historyReplayPublicationHeld) {
      _applyReceivedSessionUpdates();
      _state = _state.copyWith(timeline: _timelineBuilder.snapshot());
    }
    if (!_state.attached || _state.promptStatus == AcpPromptStatus.idle) {
      _currentModelChange = null;
    }
    if (_state.lastStopReason != null) {
      _hadCompletedTurn = true;
    }
    // The turn a choice waited for has ended, so it is in force. An agent
    // that did otherwise says so in its next report.
    if (_state.promptStatus == AcpPromptStatus.idle &&
        _state.deferredConfigOptionIds.isNotEmpty) {
      _deferredConfigValues.clear();
      _state = _state.copyWith(deferredConfigOptionIds: const <String>{});
    }
    if (syncActiveModel) {
      _syncActiveModelMetadata(fromRemote: fromRemoteBaseline);
    }
    final nextNeedsAuth =
        _state.status == AcpConnectionStatus.authenticationRequired ||
        (_state.error?.kind.requiresAuthentication ?? false);
    if (!nextNeedsAuth) {
      _authRequiredQuerySequence = null;
      _authRequiredUpdateCount = null;
    } else if (!previousNeedsAuth) {
      _authRequiredQuerySequence = _holdsAttachment
          ? attachment.authStatus.querySequence
          : 0;
      _authRequiredUpdateCount = _holdsAttachment
          ? attachment.authStatus.updateCount
          : 0;
    }
    if ((_state.childStates.isNotEmpty ||
            _state.childUsages.isNotEmpty ||
            _state.liveTools.isNotEmpty ||
            _state.promptSuggestions.isNotEmpty) &&
        (!_state.attached ||
            _state.status == AcpConnectionStatus.reconnecting ||
            _state.status == AcpConnectionStatus.closed ||
            _state.status == AcpConnectionStatus.failed)) {
      _state = _state.copyWith(
        childStates: const {},
        childUsages: const {},
        liveTools: const {},
        promptSuggestions: const <AcpPromptSuggestion>[],
      );
    }
    // Only a ready, attached connection confirms background work.
    if (!_state.attached || _state.status != AcpConnectionStatus.ready) {
      _backgroundWork.reset();
      if (!_state.backgroundWork.isEmpty) {
        _state = _state.copyWith(backgroundWork: AcpBackgroundWork.none);
      }
    } else {
      final next = _effectiveBackgroundWork();
      if (next != _state.backgroundWork) {
        _state = _state.copyWith(backgroundWork: next);
      }
    }
    // Rebuild under a new identity through the single copyWith path so no
    // field can ever be silently dropped when the key changes.
    if (key != null && key != _state.key) {
      _state = _state.copyWith(key: key);
    }
    if (notifyManager) {
      if (_coalescingSessionUpdateNotifications ||
          _historyReplayPublicationHeld) {
        _managerNotificationPending = true;
      } else {
        _managerNotificationPending = false;
        _manager._onControllerChanged(this);
      }
    }
    if (previousStatus != AcpConnectionStatus.ready &&
        _state.status == AcpConnectionStatus.ready) {
      // All readiness transitions resume held input, including app-restart
      // loads, authentication, and automatic SSH recovery. Defer until the
      // caller finishes binding subscriptions and publishing the session.
      scheduleMicrotask(() {
        unawaited(_drainPromptQueue());
        // Not sooner: an agent may read its limits through a session.
        unawaited(refreshQuota());
      });
    }
  }

  AcpSessionError _mapPromptError(Object error) {
    final mapped = _mapClientError(error);
    if (mapped.kind != AcpSessionErrorKind.protocol ||
        error is! AcpRemoteException) {
      return mapped;
    }
    final said = classifyAcpUsageLimit(error.message, error.data);
    final reached = mapped.limit;
    final limit = reached == null ? said : reached.resolveKind(said);
    if (limit == null) return mapped;
    // Capture the failed turn before a pre-admission rejection restores
    // the prior transcript model. Do not offer for a different selection.
    final selected = resolveAcpSessionModel(
      providerId: _key.providerId,
      configOptions: _state.configOptions,
      modelState: _state.modelState,
    );
    final active = _state.activeModel;
    if (active != null && selected != null && !active.sameModelAs(selected)) {
      return mapped;
    }
    final target = acpResetTarget(
      providerId: _key.providerId,
      model: active ?? selected,
      limit: limit,
    );
    if (target == null) return mapped;
    return AcpSessionError(
      kind: mapped.kind,
      message: mapped.message,
      retryable: mapped.retryable,
      resetTarget: target,
      limit: mapped.limit,
    );
  }

  AcpSessionError _mapQuotaExceeded(AcpRemoteException error) {
    final reached = AcpReachedLimit.fromErrorData(error.data, _state.quota);
    return AcpSessionError(
      kind: AcpSessionErrorKind.protocol,
      message: _quotaExceededMessage(error, reached),
      limit: reached,
    );
  }

  AcpSessionError _mapClientError(Object error) => switch (error) {
    AcpUnsupportedCapabilityException() => const AcpSessionError(
      kind: AcpSessionErrorKind.unsupportedCapability,
      message: 'The agent does not support this operation.',
    ),
    AcpRequestTimeoutException() => const AcpSessionError(
      kind: AcpSessionErrorKind.timeout,
      message: 'The agent request timed out.',
    ),
    AcpProtocolException() => const AcpSessionError(
      kind: AcpSessionErrorKind.protocol,
      message: 'The agent sent invalid protocol data.',
    ),
    AcpRequestCancelledException() => const AcpSessionError(
      kind: AcpSessionErrorKind.cancelled,
      message: 'The request was cancelled.',
    ),
    AcpRemoteException(:final code, :final message)
        when _isAcpAuthenticationRequired(message) ||
            (code == acpAuthRequiredErrorCode &&
                (_knownInitialization?.authMethods.isNotEmpty ?? false)) =>
      const AcpSessionError(
        kind: AcpSessionErrorKind.authenticationRequired,
        message: 'The agent requires authentication.',
      ),
    final AcpRemoteException remote
        when AcpCopilotEventBridge.isDeadSessionError(remote) =>
      const AcpSessionError(
        kind: AcpSessionErrorKind.providerExited,
        message: 'The Copilot session expired and must be restarted.',
        retryable: true,
      ),
    AcpRemoteException(code: -31001) => const AcpSessionError(
      kind: AcpSessionErrorKind.protocol,
      message: 'Rate limit reached. Please wait a moment and try again.',
      retryable: true,
    ),
    final AcpRemoteException remote
        when remote.code == acpQuotaExceededErrorCode =>
      _mapQuotaExceeded(remote),
    final AcpRemoteException remote => AcpSessionError(
      kind: AcpSessionErrorKind.protocol,
      message: _safeAcpRemoteError(remote),
    ),
    AcpConnectionClosedException() => const AcpSessionError(
      kind: AcpSessionErrorKind.transport,
      message: 'The agent connection closed.',
      retryable: true,
    ),
    AcpRequestLostException(:final maybeDelivered) => AcpSessionError(
      kind: AcpSessionErrorKind.transport,
      message: maybeDelivered
          ? 'The connection dropped before the agent answered.'
          : 'The connection dropped before your message reached the agent.',
    ),
    MonkeyMuxAcpBridgeException() => _manager._mapBridgeError(error),
    _ => const AcpSessionError(
      kind: AcpSessionErrorKind.unknown,
      message: 'The agent session encountered an error.',
    ),
  };
}

bool _isAcpSessionAlreadyLoadedError(
  AcpRemoteException error,
  String sessionId,
) {
  if (error.code != -32602 || sessionId.isEmpty) return false;
  final message = error.message.trim();
  final lower = message.toLowerCase();
  const prefix = 'session ';
  if (!lower.startsWith(prefix)) return false;
  for (final suffix in const <String>[
    ' is already loaded',
    ' is already loaded.',
    ' is already loaded!',
  ]) {
    if (!lower.endsWith(suffix)) continue;
    final namedSessionId = message.substring(
      prefix.length,
      message.length - suffix.length,
    );
    // Provider prose is case-insensitive; the opaque identity is byte-exact.
    return namedSessionId == sessionId;
  }
  return false;
}

bool _isAcpSessionNotFoundError(AcpRemoteException error) {
  // ACP / JSON-RPC resource-not-found code (-32002) on session/load or
  // session/resume specifically signals a missing session.
  if (error.code == -32002) return true;
  // Never confuse method not found (-32601) or authentication errors with a
  // missing session.
  if (error.code == -32601) return false;
  final combined = [
    error.message,
    ?_acpRemoteErrorDetail(error.data),
  ].join(' ').toLowerCase();
  if (_isAcpAuthenticationRequired(combined)) return false;
  return combined.contains('session not found') ||
      combined.contains('conversation not found') ||
      combined.contains('no conversation found') ||
      combined.contains('no session found') ||
      combined.contains('no such session') ||
      combined.contains('unknown session') ||
      combined.contains('session does not exist') ||
      combined.contains('conversation does not exist') ||
      combined.contains('thread not found') ||
      combined.contains('no rollout found') ||
      (combined.contains('session') &&
          (combined.contains('not found') ||
              combined.contains('does not exist') ||
              combined.contains('enoent'))) ||
      (combined.contains('conversation') &&
          (combined.contains('not found') ||
              combined.contains('does not exist')));
}

bool _isAcpAuthenticationRequired(String message) {
  final normalized = message.trim().toLowerCase();
  return normalized.contains('authentication required') ||
      normalized.contains('not authenticated') ||
      normalized.contains('unauthorized');
}

/// JSON-RPC messages that only name the error class.
///
/// The ACP SDKs answer an exception a handler raised with one of these and
/// put the actual reason in `data` (Python and TypeScript: `data.details`;
/// Rust: a string). Hermes reports every gateway failure that way, so
/// showing only the message left users with "Internal error".
const _genericJsonRpcErrorMessages = <String>{
  'error',
  'internal error',
  'invalid params',
  'invalid request',
  'method not found',
  'parse error',
  'remote error',
  'server error',
};

String _compactAcpErrorText(String text) => text
    .replaceAll(RegExp(r'[\x00-\x1F\x7F]+'), ' ')
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();

/// The agent's own explanation carried in a JSON-RPC error's [data], or
/// `null` when it has none.
String? _acpRemoteErrorDetail(Object? data) {
  final raw = switch (data) {
    final String text => text,
    final Map<Object?, Object?> map => <Object?>[
      map['details'],
      map['detail'],
      map['message'],
    ].whereType<String>().firstWhereOrNull((value) => value.trim().isNotEmpty),
    _ => null,
  };
  if (raw == null) return null;
  final compact = _compactAcpErrorText(raw);
  return compact.isEmpty ? null : compact;
}

/// The agent's own words for a [reached] usage limit, which a code in front
/// would not explain any better.
String _quotaExceededMessage(
  AcpRemoteException error,
  AcpReachedLimit reached,
) {
  final message = _compactAcpErrorText(error.message);
  final words = message.toLowerCase().replaceFirst(RegExp(r'\.$'), '');
  if (words.isEmpty ||
      words == 'quota exceeded' ||
      _genericJsonRpcErrorMessages.contains(words)) {
    final label = reached.label;
    if (label == null) return 'Usage limit reached.';
    return label.toLowerCase().contains('limit')
        ? '$label reached.'
        : '$label: limit reached.';
  }
  const maxChars = 240;
  return message.length <= maxChars
      ? message
      : '${message.substring(0, maxChars - 1)}…';
}

String _safeAcpRemoteError(AcpRemoteException error) {
  final code = error.code;
  final message = _compactAcpErrorText(error.message);
  final generic =
      message.isEmpty ||
      _genericJsonRpcErrorMessages.contains(
        message.toLowerCase().replaceFirst(RegExp(r'\.$'), ''),
      );
  final text = (generic ? _acpRemoteErrorDetail(error.data) : null) ?? message;
  if (text.isEmpty) {
    return 'The agent rejected the request ($code).';
  }
  const maxChars = 180;
  final bounded = text.length <= maxChars
      ? text
      : '${text.substring(0, maxChars - 1)}…';
  return 'The agent rejected the request ($code): $bounded';
}

/// Internal launch outcome union.
sealed class _LaunchOutcome {
  const _LaunchOutcome();
}

final class _ResolvedLaunch extends _LaunchOutcome {
  const _ResolvedLaunch({
    required this.providerId,
    required this.label,
    required this.argv,
    this.startsInHomeDirectory = false,
    this.origin,
  });

  final AcpWindowOrigin? origin;
  bool get isProjectWorkspace =>
      origin?.projectIdentity != null &&
      origin?.backend == RemoteMuxBackend.monkeyMux;
  final String providerId;
  final String label;
  final List<String> argv;

  /// Whether new sessions start in the host home folder whatever directory
  /// was requested (a custom agent's working-directory policy).
  final bool startsInHomeDirectory;
}

final class _LaunchError extends _LaunchOutcome {
  const _LaunchError(this.error);
  final AcpSessionError error;
}

class _LaunchException implements Exception {
  _LaunchException(this.key, this.error, {this.terminalAuthentication});
  final AcpSessionKey? key;
  final AcpSessionError error;
  final AcpTerminalAuthLaunch? terminalAuthentication;
}

/// Concrete workspace for one session: decrypted MCP server definitions and
/// resolved absolute additional directories. Held only in memory.
final class _ResolvedWorkspace {
  const _ResolvedWorkspace({
    this.instructions,
    this.systemPromptMode = AcpSystemPromptMode.append,
    this.mcpServerIds = const <String>[],
    this.mcpServers = const <AcpMcpServerConfig>[],
    this.additionalDirectories = const <String>[],
    this.initialConfigOptions = const <String, Object>{},
    this.initialConfigModelOptionIds = const <String>{},
  });

  /// Selected server ids to persist, or `null` when defaults are unresolved.
  final String? instructions;
  final AcpSystemPromptMode systemPromptMode;
  final List<String>? mcpServerIds;
  final List<AcpMcpServerConfig> mcpServers;
  final List<String> additionalDirectories;

  /// Picks sent only on `session/new`, never persisted or re-sent.
  final Map<String, Object> initialConfigOptions;

  /// Model selector ids among [initialConfigOptions].
  final Set<String> initialConfigModelOptionIds;

  /// Returns a copy without one-time `session/new` picks, used when restarting
  /// an already-established session so stale sheet picks are never re-sent.
  _ResolvedWorkspace withoutInitialConfigOptions() =>
      initialConfigOptions.isEmpty && initialConfigModelOptionIds.isEmpty
      ? this
      : _ResolvedWorkspace(
          instructions: instructions,
          systemPromptMode: systemPromptMode,
          mcpServerIds: mcpServerIds,
          mcpServers: mcpServers,
          additionalDirectories: additionalDirectories,
        );

  /// Whether the agent would set a running session up the same for [other].
  bool setsUpLike(_ResolvedWorkspace other) =>
      instructions == other.instructions &&
      systemPromptMode == other.systemPromptMode &&
      listEquals(mcpServers, other.mcpServers) &&
      listEquals(additionalDirectories, other.additionalDirectories);

  AcpSessionWorkspaceOptions get options => AcpSessionWorkspaceOptions(
    mcpServerIds: mcpServerIds,
    additionalDirectories: additionalDirectories,
  );
}

/// Provider for the production [AcpBridgeConnector].
final acpBridgeConnectorProvider = Provider<AcpBridgeConnector>((ref) {
  final bridgeService = ref.watch(monkeyMuxAcpBridgeServiceProvider);
  final sshService = ref.watch(sshServiceProvider);
  Future<SshSession> resolve(int hostId, [String? bridgeId]) async {
    final session = MonkeyMuxService.nativeChatSession(
      sshService.getSessionsForHost(hostId),
      bridgeId: bridgeId,
    );
    if (session == null) {
      throw StateError('No active SSH session for host $hostId.');
    }
    return session;
  }

  return MonkeyMuxAcpBridgeConnector(
    bridgeService: bridgeService,
    monkeyMux: ref.watch(monkeyMuxServiceProvider),
    orchestratorPolicyCoordinator: ref.watch(
      hostOrchestratorPolicyCoordinatorProvider,
    ),
    sessionResolver: resolve,
    bridgeSessionResolver: resolve,
    connectionSessionResolver: (connectionId) async {
      final session = sshService.getSession(connectionId);
      if (session == null) {
        throw const MonkeyMuxAcpBridgeException(
          MonkeyMuxAcpBridgeErrorKind.helperUnavailable,
          'The originating MonkeyMux workspace connection is no longer active.',
        );
      }
      return session;
    },
  );
});

/// Provider for the [AcpSessionManager].
final acpSessionManagerProvider = Provider<AcpSessionManager>((ref) {
  final sshService = ref.watch(sshServiceProvider);
  final mux = ref.watch(monkeyMuxServiceProvider);
  final manager = AcpSessionManager(
    connector: ref.watch(acpBridgeConnectorProvider),
    windowOrigin: (id) {
      final session = sshService.getSession(id);
      return session == null || session.isClosing
          ? null
          : acpWindowOrigin(session);
    },
    ownsWindow: (origin, key) {
      final session = sshService.getSession(origin.connectionId);
      if (session == null ||
          session.hostId != key.hostId ||
          session.isClosing) {
        return false;
      }
      final workspace = MonkeyMuxService.workspaceName(session);
      if (workspace == null || workspace != origin.workspace) return false;
      final snapshot = mux.confirmedWindowSnapshot(session, workspace);
      return snapshot != null &&
          snapshot.windows.any(
            (window) =>
                window.nativeAcpBridgeId == key.bridgeId &&
                window.nativeAcpProviderId == key.providerId,
          );
    },
    recentSessions: ref.watch(acpRecentSessionsServiceProvider),
    workspaceInstructions: ref.watch(acpWorkspaceInstructionsProvider),
    mcpServerService: ref.watch(acpMcpServerServiceProvider),
    customProviders: ref.watch(acpCustomProviderServiceProvider),
    modelProviders: ref.watch(acpModelProviderStoreProvider),
    agentConfig: ref.watch(acpAgentConfigStoreProvider),
    savedChats: ref.watch(acpSavedChatStoreProvider),
    authBrowserSessionFactory: (hostId) => AcpAuthBrowserSession(
      sshSession: sshService.getSessionsForHost(hostId).firstOrNull,
    ),
    isProUnlocked: () =>
        ref.read(monetizationServiceProvider).currentState.isProUnlocked,
    telemetry: AcpTelemetryAdapter(ref.watch(telemetryServiceProvider)),
  );
  ref.onDispose(manager.dispose);
  return manager;
});

/// Streams the aggregate ACP session manager state.
final acpSessionManagerStateProvider = StreamProvider<AcpSessionManagerState>(
  (ref) => ref.watch(acpSessionManagerProvider).states,
);

typedef _TimelineWrite = void Function(AcpTimelineBuilder timeline);
