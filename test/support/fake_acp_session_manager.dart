// ignore_for_file: public_member_api_docs

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_authentication.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_elicitation.dart';
import 'package:monkeyssh/domain/models/acp_handoff.dart';
import 'package:monkeyssh/domain/models/acp_mcp_server.dart';
import 'package:monkeyssh/domain/models/acp_permission_policy.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_recent_session.dart';
import 'package:monkeyssh/domain/models/acp_session_cursors.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_session_workspace.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/domain/models/monkeymux_acp_bridge.dart';
import 'package:monkeyssh/domain/services/acp_bridge_connector.dart';
import 'package:monkeyssh/domain/services/acp_client.dart';
import 'package:monkeyssh/domain/services/acp_json_rpc_connection.dart';
import 'package:monkeyssh/domain/services/acp_recent_sessions_service.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/monkeymux_installer_service.dart';

class _FakeAcpConnector extends Fake implements AcpBridgeConnector {}

class _FakeAcpRecentSessions extends Fake implements AcpRecentSessionsService {}

/// A real [AcpSessionManager] that records composer prompts and cancels
/// instead of sending them.
class RecordingAcpSessionManager extends AcpSessionManager {
  RecordingAcpSessionManager()
    : super(
        connector: _FakeAcpConnector(),
        recentSessions: _FakeAcpRecentSessions(),
        isProUnlocked: () => true,
      );

  final List<List<AcpContentBlock>> prompts = <List<AcpContentBlock>>[];
  int cancelCount = 0;
  Object? throwOnPrompt;
  Completer<void>? promptGate;

  int get promptCount => prompts.length;

  List<AcpContentBlock>? get lastPrompt => prompts.lastOrNull;

  @override
  Future<AcpPromptResult> prompt(
    AcpSessionKey key,
    List<AcpContentBlock> content, {
    void Function(String localMessageId)? onQueued,
  }) async {
    prompts.add(List<AcpContentBlock>.of(content));
    final gate = promptGate;
    if (gate != null) {
      await gate.future;
    }
    final error = throwOnPrompt;
    if (error != null) {
      // ignore: only_throw_errors
      throw error;
    }
    return const AcpPromptResult(stopReason: AcpStopReason.endTurn);
  }

  @override
  Future<void> cancelPrompt(AcpSessionKey key) async {
    cancelCount++;
  }
}

/// A [RecordingAcpSessionManager] that simulates a local FIFO prompt queue so
/// composer and persistence tests can exercise cancel and in-place edit flows.
class QueuedAcpSessionManager extends RecordingAcpSessionManager {
  var _nextLocalId = 1;

  /// Queued prompts by local message id, in FIFO order.
  final Map<
    String,
    ({List<AcpContentBlock> content, Completer<AcpPromptResult> completer})
  >
  queued =
      <
        String,
        ({List<AcpContentBlock> content, Completer<AcpPromptResult> completer})
      >{};

  /// The local message id currently held for editing, if any.
  String? editingId;

  /// Calls made to [endEditingQueuedPrompt].
  final List<String> endedEditingIds = <String>[];

  /// Calls made to [replaceQueuedPrompt], in order.
  final List<({String id, List<AcpContentBlock> content})> replacements =
      <({String id, List<AcpContentBlock> content})>[];

  /// Optional error thrown synchronously by [replaceQueuedPrompt].
  Object? throwOnReplace;

  @override
  Future<AcpPromptResult> prompt(
    AcpSessionKey key,
    List<AcpContentBlock> content, {
    void Function(String localMessageId)? onQueued,
  }) {
    final snapshot = List<AcpContentBlock>.of(content);
    prompts.add(snapshot);
    final id = 'local-user-${_nextLocalId++}';
    final completer = Completer<AcpPromptResult>();
    queued[id] = (content: snapshot, completer: completer);
    onQueued?.call(id);
    return completer.future;
  }

  @override
  bool cancelQueuedPrompt(AcpSessionKey key, String localMessageId) {
    final removed = queued.remove(localMessageId);
    if (removed == null) return false;
    if (editingId == localMessageId) editingId = null;
    if (!removed.completer.isCompleted) {
      removed.completer.completeError(
        const AcpQueuedPromptCancelledException(),
      );
    }
    return true;
  }

  @override
  List<AcpContentBlock>? beginEditingQueuedPrompt(
    AcpSessionKey key,
    String localMessageId,
  ) {
    final entry = queued[localMessageId];
    if (entry == null) return null;
    editingId = localMessageId;
    return entry.content;
  }

  @override
  void endEditingQueuedPrompt(AcpSessionKey key, String localMessageId) {
    endedEditingIds.add(localMessageId);
    if (editingId == localMessageId) {
      editingId = null;
    }
  }

  @override
  bool replaceQueuedPrompt(
    AcpSessionKey key,
    String localMessageId,
    List<AcpContentBlock> content,
  ) {
    final existing = queued[localMessageId];
    if (existing == null) return false;
    final error = throwOnReplace;
    if (error != null) {
      // ignore: only_throw_errors
      throw error;
    }
    final snapshot = List<AcpContentBlock>.of(content);
    queued[localMessageId] = (content: snapshot, completer: existing.completer);
    replacements.add((id: localMessageId, content: snapshot));
    if (editingId == localMessageId) editingId = null;
    return true;
  }
}

/// A controllable [AcpSessionManager] test double that records the UI actions
/// invoked against it and lets tests drive the aggregate state stream.
class FakeAcpSessionManager extends AcpSessionManager {
  FakeAcpSessionManager({
    List<AcpSessionState> sessions = const <AcpSessionState>[],
    this.recents = const <AcpRecentSessionRef>[],
    this.lastSelected,
    bool isProUnlocked = false,
  }) : _current = AcpSessionManagerState(sessions: sessions),
       super(
         connector: _FakeAcpConnector(),
         recentSessions: _FakeAcpRecentSessions(),
         isProUnlocked: () => isProUnlocked,
       );

  AcpSessionManagerState _current;
  List<AcpRecentSessionRef> recents;

  /// Chats this device saved, which [showSavedChat] adds to the sessions once
  /// [loadSavedChats] has read them.
  final List<AcpSessionState> savedChats = <AcpSessionState>[];

  /// Hosts [loadSavedChats] was called for.
  final List<int> savedChatLoads = <int>[];

  /// Holds [loadSavedChats] after the first chat.
  Completer<void>? otherSavedChats;
  bool _savedChatsRead = false;
  AcpSessionKey? lastSelected;
  final StreamController<AcpSessionManagerState> _emitter =
      StreamController<AcpSessionManagerState>.broadcast();

  final List<String> stopped = <String>[];
  final List<String> detached = <String>[];
  final List<String> deleted = <String>[];
  final List<String> archived = <String>[];
  final List<(String, String)> archivedRemote = <(String, String)>[];
  final List<(String, String)> unarchivedRemote = <(String, String)>[];
  AcpSessionError? archiveRemoteError;
  AcpSessionError? unarchiveRemoteError;
  final List<String> selected = <String>[];
  final Map<String, AcpSessionKey> sessionKeySuccessors =
      <String, AcpSessionKey>{};
  final List<({String key, bool resetAttempts})> retryReconnectCalls = [];
  bool retryReconnectResult = true;
  final List<({int hostId, String providerId, String cwd})> starts = [];
  final startConnectionIds = <int?>[];

  /// Handed out by [takeReturnedPrompts], by session key value.
  final Map<String, List<List<AcpContentBlock>>> returnedPrompts =
      <String, List<List<AcpContentBlock>>>{};

  /// Bump after changing [returnedPrompts].
  final ValueNotifier<int> returnedRevision = ValueNotifier<int>(0);

  @override
  ValueListenable<int> get returnedPromptsRevision => returnedRevision;

  @override
  List<List<AcpContentBlock>> takeReturnedPrompts(AcpSessionKey key) =>
      returnedPrompts.remove(key.value) ?? const <List<AcpContentBlock>>[];

  @override
  void restoreReturnedPrompts(
    AcpSessionKey key,
    List<List<AcpContentBlock>> prompts,
  ) => returnedPrompts.putIfAbsent(key.value, () => []).insertAll(0, prompts);

  @override
  void moveReturnedPrompts(AcpSessionKey from, AcpSessionKey to) {
    final moved = returnedPrompts.remove(from.value);
    if (moved != null) {
      returnedPrompts.putIfAbsent(to.value, () => []).insertAll(0, moved);
    }
  }

  /// Answered by [setupFailure], by session key value.
  final Map<String, AcpSetupFailure> setupFailures =
      <String, AcpSetupFailure>{};

  /// Keys [retrySetup] was asked to start again.
  final List<AcpSessionKey> retriedSetups = <AcpSessionKey>[];

  /// Published by [retrySetup] as the fresh start's session.
  AcpSessionState? retrySetupState;

  /// When set, [retrySetup] ends with this once it has published
  /// [retrySetupState], instead of starting it.
  Completer<AcpSessionLaunchResult>? retrySetupOutcome;

  /// Keys [loadEarlierMessages] was called with.
  final List<String> earlierMessageLoads = <String>[];

  @override
  bool loadEarlierMessages(AcpSessionKey key) {
    earlierMessageLoads.add(key.value);
    return true;
  }

  @override
  bool retryReconnect(AcpSessionKey key, {bool resetAttempts = false}) {
    retryReconnectCalls.add((key: key.value, resetAttempts: resetAttempts));
    return retryReconnectResult;
  }

  @override
  AcpSetupFailure? setupFailure(AcpSessionKey key) => setupFailures[key.value];

  @override
  Future<AcpSessionLaunchResult> retrySetup(
    AcpSessionKey key, {
    AcpAuthenticationChooser? chooseAuthentication,
    List<AcpSessionKey> replace = const <AcpSessionKey>[],
    ValueChanged<AcpSessionKey>? onSessionPublished,
  }) async {
    retriedSetups.add(key);
    final retried = retrySetupState;
    if (retried == null) {
      return AcpSessionLaunchFailed(
        key,
        const AcpSessionError(
          kind: AcpSessionErrorKind.unknown,
          message: 'Retry failed.',
        ),
      );
    }
    setupFailures.remove(key.value);
    emit(AcpSessionManagerState(sessions: [..._current.sessions, retried]));
    onSessionPublished?.call(retried.key);
    final outcome = retrySetupOutcome;
    if (outcome != null) return outcome.future;
    return AcpSessionLaunchStarted(retried.key);
  }

  /// Published by [startNewSession] as soon as it starts, as the manager does
  /// once the bridge exists, before the launch completes.
  AcpSessionState? startSetupState;

  /// Holds [startNewSession] after it published [startSetupState].
  Completer<void>? startSetupGate;
  final List<AcpLaunchCommand?> startLaunchOverrides = <AcpLaunchCommand?>[];
  final List<bool> startAutoApprovePermissions = <bool>[];
  final List<AcpPermissionPolicy> startPermissionPolicies =
      <AcpPermissionPolicy>[];
  final List<AcpPermissionPolicy> reconnectPermissionPolicies =
      <AcpPermissionPolicy>[];
  final List<AcpSessionWorkspaceOptions?> startWorkspaces =
      <AcpSessionWorkspaceOptions?>[];
  final List<AcpSessionWorkspaceOptions?> reconnectWorkspaces =
      <AcpSessionWorkspaceOptions?>[];

  /// Whether each [reconnectSession] call asked to take the input over.
  final List<bool> reconnectTakeOvers = <bool>[];

  /// The `stillWanted` check of each reconnect, in call order.
  final List<bool Function()?> reconnectStillWanted = <bool Function()?>[];

  /// MCP servers returned by [loadMcpServers].
  List<AcpMcpServerConfig> mcpServers = const <AcpMcpServerConfig>[];
  final List<bool> reconnectUserInitiated = [];
  final List<bool> reconnectSelectOnSuccess = <bool>[];
  final List<List<AcpSessionKey>> reconnectReplaceKeys =
      <List<AcpSessionKey>>[];
  final List<MonkeyMuxAcpBridgeMetadata?> reconnectKnownBridges =
      <MonkeyMuxAcpBridgeMetadata?>[];
  final List<(String, String)> permissionResponses = <(String, String)>[];
  final List<({int hostId, String bridgeId})> releasedMuxBridges = [];

  /// Bridges [closingMuxWindow] was told the user is closing the window of.
  final List<({int hostId, String bridgeId})> closingMuxBridges = [];
  final Map<String, String> pendingWriteContents = <String, String>{};
  final List<String> declinedElicitations = <String>[];

  /// Results returned by successive [forkSession] calls, consumed FIFO. When
  /// exhausted, a safe failure is returned.
  final List<AcpSessionLaunchResult> forkResults = <AcpSessionLaunchResult>[];
  int forkCount = 0;
  final List<List<AcpSessionKey>> forkReplaceKeys = <List<AcpSessionKey>>[];

  /// Cursor of each fork request, `null` for a whole-session fork.
  final List<String?> forkCursorIds = <String?>[];

  /// Cursor of each [rewindSession] request.
  final List<String> rewindCursorIds = <String>[];

  /// The cursor that each request to fork or rewind had from the page of its
  /// message.
  final List<AcpSessionCursor?> pagedCursors = <AcpSessionCursor?>[];

  /// Answers [rewindSession]; success when null.
  Future<AcpRewindResult> Function()? onRewind;

  /// Result returned by [startNewSession]; defaults to a safe failure.
  AcpSessionLaunchResult startNewSessionResult = const AcpSessionLaunchFailed(
    null,
    AcpSessionError(kind: AcpSessionErrorKind.unknown, message: 'No launch.'),
  );

  /// FIFO start results consumed before [startNewSessionResult].
  final List<AcpSessionLaunchResult> startNewSessionResults = [];

  /// FIFO reconnect results consumed before the fallback result.
  final List<AcpSessionLaunchResult> reconnectSessionResults = [];

  /// Fallback returned by [reconnectSession]; defaults to a safe failure.
  AcpSessionLaunchResult reconnectSessionResult = const AcpSessionLaunchFailed(
    null,
    AcpSessionError(kind: AcpSessionErrorKind.unknown, message: 'No resume.'),
  );

  /// Answers [reconnectSession] for a bridge, by bridge id, once completed.
  /// Until then that bridge's chat is still loading.
  final Map<String, Completer<AcpSessionLaunchResult>> reconnectOutcomes = {};

  /// FIFO gates, one per [startNewSession] call, each holding that start
  /// before it publishes a session.
  final List<Completer<void>> startGates = [];

  /// Optional manager state installed immediately before a successful resume
  /// result is returned.
  AcpSessionState? reconnectSessionState;

  /// Remote bridges returned by [listRemoteBridges].
  List<MonkeyMuxAcpBridgeMetadata> remoteBridges = const [];

  final List<
    ({
      int hostId,
      String providerId,
      String bridgeId,
      String acpSessionId,
      String cwd,
    })
  >
  reconnects = [];

  final List<(String, Object)> configOptionSets = <(String, Object)>[];

  /// When set, [setConfigOption] throws this error.
  Exception? setConfigOptionError;

  /// Prompts sent with [prompt], in call order.
  final List<List<AcpContentBlock>> sentPrompts = <List<AcpContentBlock>>[];

  /// The key each of [sentPrompts] was sent to.
  final List<AcpSessionKey> sentPromptKeys = <AcpSessionKey>[];

  /// When set, [prompt] fails with this error.
  Object? promptError;

  /// The stop reason [prompt] ends with.
  AcpStopReason promptStopReason = AcpStopReason.endTurn;

  /// Revocation checks for newly started sessions.
  final List<bool Function()?> startStillWanted = [];

  /// Pending handoff contexts passed to [startNewSession], in call order.
  final List<AcpPendingHandoffContext?> startPendingHandoffContexts =
      <AcpPendingHandoffContext?>[];

  /// Replace lists passed to [startNewSession], in call order.
  final List<List<AcpSessionKey>> startReplaceLists = <List<AcpSessionKey>>[];

  /// Session keys whose pending handoff context was dismissed.
  final List<AcpSessionKey> clearedPendingHandoffKeys = <AcpSessionKey>[];

  /// Sign-in choosers passed to [startNewSession], in call order.
  final List<AcpAuthenticationChooser?> startChoosers =
      <AcpAuthenticationChooser?>[];

  /// Sign-in choosers passed to [reconnectSession], in call order.
  final List<AcpAuthenticationChooser?> reconnectChoosers =
      <AcpAuthenticationChooser?>[];

  /// When set, a launch with a chooser asks it with this request before
  /// returning its configured result. The choices are recorded.
  AcpAuthenticationRequest? authenticationRequest;
  final List<AcpAuthenticationChoice?> authenticationChoices =
      <AcpAuthenticationChoice?>[];

  /// Agent sign-in methods sent through [authenticateSession].
  final List<String> authenticatedMethodIds = <String>[];

  /// Error returned by [authenticateSession]; `null` means success.
  AcpSessionError? authenticateSessionError;

  /// Optional gate holding [authenticateSession] until completed.
  Completer<void>? authenticateSessionGate;

  /// Sessions logged out through [logout].
  final List<String> loggedOut = <String>[];

  /// Terminal login returned by [terminalAuthenticationLaunch].
  AcpTerminalAuthLaunch? terminalLaunch;
  final List<bool> autoApprovePermissionSets = <bool>[];
  final List<AcpPermissionPolicy> permissionPolicySets =
      <AcpPermissionPolicy>[];
  final List<String> modeSets = <String>[];
  final List<String> modelSets = <String>[];
  final List<(AcpSessionKey, String)> cancelledToolCalls =
      <(AcpSessionKey, String)>[];
  final List<(AcpSessionKey, String)> cancelledTerminals =
      <(AcpSessionKey, String)>[];

  void emit(AcpSessionManagerState state) {
    _leases.removeWhere((key, _) => state.byKeyValue(key)?.isLive != true);
    _current = state;
    _emitter.add(state);
  }

  void recordSessionKeySuccessor(AcpSessionKey from, AcpSessionKey to) {
    sessionKeySuccessors[from.value] = to;
  }

  @override
  AcpSessionManagerState get state => _current;

  final _leases = <String, Object>{};

  @override
  Object? liveSessionLease(AcpSessionKey key) {
    final session = _current.byKeyValue(key.value);
    if (session == null ||
        !session.attached ||
        session.status != AcpConnectionStatus.ready) {
      return null;
    }
    return _leases.putIfAbsent(key.value, Object.new);
  }

  @override
  AcpSessionKey resolveCurrentKey(AcpSessionKey key) =>
      sessionKeySuccessors[key.value] ?? key;

  @override
  Stream<AcpSessionManagerState> get states async* {
    yield _current;
    yield* _emitter.stream;
  }

  @override
  Future<void> loadSavedChats(
    int hostId, {
    String? firstBridgeId,
    void Function()? onRead,
  }) async {
    savedChatLoads.add(hostId);
    await Future<void>.value();
    _savedChatsRead = true;
    onRead?.call();
    await otherSavedChats?.future;
  }

  @override
  AcpSessionState? showSavedChat({
    required int hostId,
    required String? providerId,
    required String bridgeId,
    required bool Function(String acpSessionId) matches,
  }) {
    final saved = savedChats
        .where(
          (chat) =>
              _savedChatsRead &&
              chat.key.hostId == hostId &&
              (providerId == null || chat.key.providerId == providerId) &&
              chat.key.bridgeId == bridgeId &&
              matches(chat.key.acpSessionId),
        )
        .firstOrNull;
    if (saved == null) return null;
    savedChats.remove(saved);
    emit(AcpSessionManagerState(sessions: [..._current.sessions, saved]));
    return saved;
  }

  @override
  Future<List<AcpRecentSessionRef>> loadRecentSessions() async => recents;

  @override
  Future<List<MonkeyMuxAcpBridgeMetadata>> listRemoteBridges(
    int hostId,
  ) async => remoteBridges;

  @override
  Future<AcpSessionKey?> loadLastSelected() async => lastSelected;

  @override
  Future<List<AcpMcpServerConfig>> loadMcpServers() async => mcpServers;

  @override
  Future<void> selectSession(AcpSessionKey key) async {
    selected.add(key.value);
  }

  @override
  Future<void> releaseSessionsForClosingMuxWindow({
    required int hostId,
    required String bridgeId,
  }) async {
    releasedMuxBridges.add((hostId: hostId, bridgeId: bridgeId));
  }

  @override
  VoidCallback closingMuxWindow({
    required int hostId,
    required String bridgeId,
  }) {
    closingMuxBridges.add((hostId: hostId, bridgeId: bridgeId));
    return super.closingMuxWindow(hostId: hostId, bridgeId: bridgeId);
  }

  /// Keys [restartSession] was called with.
  final List<AcpSessionKey> restartedSessions = <AcpSessionKey>[];

  /// When set, [restartSession] returns this session key (and emits it).
  AcpSessionState? restartSessionState;

  /// Optional error returned by [restartSession].
  AcpSessionError? restartSessionError;

  /// Optional key published via `onSessionPublished` before [restartSessionGate]
  /// completes (and retained if [restartSessionError] fails after publish).
  AcpSessionKey? restartPublishedKey;

  /// Optional gate delaying completion of [restartSession].
  Completer<void>? restartSessionGate;

  /// Bridges reported as shared by [isBridgeShared].
  final Set<String> sharedBridgeIds = <String>{};

  @override
  bool isBridgeShared(AcpSessionKey key) =>
      sharedBridgeIds.contains(key.bridgeId);

  @override
  Future<AcpSessionLaunchResult> restartSession(
    AcpSessionKey key, {
    AcpAuthenticationChooser? chooseAuthentication,
    ValueChanged<AcpSessionKey>? onSessionPublished,
  }) async {
    restartedSessions.add(key);
    final publishedKey = restartPublishedKey ?? restartSessionState?.key;
    final remaining = _current.sessions
        .where((session) => session.key != key)
        .toList();
    if (restartPublishedKey != null) {
      emit(AcpSessionManagerState(sessions: remaining));
      onSessionPublished?.call(restartPublishedKey!);
    }
    final gate = restartSessionGate;
    if (gate != null) {
      await gate.future;
    }
    final error = restartSessionError;
    if (error != null) {
      return AcpSessionLaunchFailed(publishedKey ?? key, error);
    }
    final next = restartSessionState;
    if (next == null) {
      return AcpSessionLaunchStarted(key);
    }
    emit(AcpSessionManagerState(sessions: [...remaining, next]));
    if (restartPublishedKey == null) {
      onSessionPublished?.call(next.key);
    }
    return AcpSessionLaunchStarted(next.key);
  }

  final _stops = StreamController<AcpSessionKey>.broadcast();

  @override
  Stream<AcpSessionKey> get sessionStops => _stops.stream;

  final _rekeys = StreamController<AcpSessionRekey>.broadcast();

  @override
  Stream<AcpSessionRekey> get sessionRekeys => _rekeys.stream;

  /// Records of [handOffSession] calls, in order.
  final List<({AcpSessionKey key, String providerId, String cwd})>
  handedOffSessions = <({AcpSessionKey key, String providerId, String cwd})>[];

  /// Launch command overrides passed to [handOffSession], in call order.
  final List<AcpLaunchCommand?> handOffLaunchOverrides = <AcpLaunchCommand?>[];

  /// Permission policies passed to [handOffSession], in call order.
  final List<AcpPermissionPolicy> handOffPermissionPolicies =
      <AcpPermissionPolicy>[];

  /// Pending handoff contexts passed to [handOffSession], in call order.
  final List<AcpPendingHandoffContext?> handOffPendingContexts =
      <AcpPendingHandoffContext?>[];

  /// Queued results returned by [handOffSession].
  final List<AcpSessionLaunchResult> handOffResults =
      <AcpSessionLaunchResult>[];

  /// Optional provisional state published via `onSessionPublished` before
  /// [handOffGate] completes.
  AcpSessionState? handOffPublishedState;

  /// Optional final state emitted when [handOffSession] succeeds.
  AcpSessionState? handOffSessionState;

  /// Optional gate delaying completion of [handOffSession].
  Completer<void>? handOffGate;

  @override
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
    final resolvedPolicy =
        permissionPolicy ??
        (autoApprovePermissions
            ? AcpPermissionPolicy.yolo
            : AcpPermissionPolicy.ask);
    handedOffSessions.add((key: key, providerId: providerId, cwd: cwd));
    handOffLaunchOverrides.add(launchCommandOverride);
    handOffPermissionPolicies.add(resolvedPolicy);
    handOffPendingContexts.add(pendingHandoffContext);
    await _askChooser(chooseAuthentication);
    final remaining = _current.sessions
        .where((session) => session.key != key)
        .toList();
    final published = handOffPublishedState;
    if (published != null) {
      emit(AcpSessionManagerState(sessions: [...remaining, published]));
      _rekeys.add((from: key, to: published.key));
      onSessionPublished?.call(published.key);
    }
    final gate = handOffGate;
    if (gate != null) {
      await gate.future;
    }
    final result = handOffResults.isNotEmpty
        ? handOffResults.removeAt(0)
        : handOffSessionState != null
        ? AcpSessionLaunchStarted(handOffSessionState!.key)
        : startNewSessionResults.isNotEmpty
        ? startNewSessionResults.removeAt(0)
        : startNewSessionResult;
    if (result case AcpSessionLaunchStarted(key: final nextKey)) {
      final nextState =
          handOffSessionState ??
          fakeAcpSession(
            key: nextKey,
            providerLabel:
                providerLabelOverride ??
                acpBuiltinProviderForId(providerId)?.label ??
                providerId,
            cwd: cwd,
          ).copyWith(
            permissionPolicy: resolvedPolicy,
            pendingHandoffContext: pendingHandoffContext,
          );
      emit(AcpSessionManagerState(sessions: [...remaining, nextState]));
      if (published == null) {
        _rekeys.add((from: key, to: nextKey));
        onSessionPublished?.call(nextKey);
      } else if (published.key != nextKey) {
        _rekeys.add((from: published.key, to: nextKey));
      }
    }
    return result;
  }

  @override
  Future<void> stopSession(AcpSessionKey key) async {
    stopped.add(key.value);
    _stops.add(key);
  }

  /// Reasons passed to [detachSession], in call order.
  final List<AcpDetachReason> detachReasons = <AcpDetachReason>[];

  @override
  Future<void> detachSession(
    AcpSessionKey key, {
    AcpDetachReason reason = AcpDetachReason.user,
  }) async {
    detached.add(key.value);
    detachReasons.add(reason);
  }

  @override
  Future<void> deleteSession(AcpSessionKey key) async {
    deleted.add(key.value);
  }

  @override
  Future<void> archiveSession(AcpSessionKey key) async {
    archived.add(key.value);
  }

  @override
  Future<AcpSessionError?> archiveRemoteSession(
    AcpSessionKey key,
    String acpSessionId, {
    Duration timeout = const Duration(seconds: 10),
  }) async {
    archivedRemote.add((key.value, acpSessionId));
    return archiveRemoteError;
  }

  @override
  Future<AcpSessionError?> unarchiveRemoteSession(
    AcpSessionKey key,
    String acpSessionId, {
    Duration timeout = const Duration(seconds: 10),
  }) async {
    unarchivedRemote.add((key.value, acpSessionId));
    return unarchiveRemoteError;
  }

  @override
  Future<void> respondToPermission(
    AcpSessionKey key,
    String requestKey,
    String optionId,
  ) async {
    permissionResponses.add((requestKey, optionId));
  }

  @override
  Future<void> cancelPermission(AcpSessionKey key, String requestKey) async {}

  @override
  String? pendingWriteContent(AcpSessionKey key, String requestKey) =>
      pendingWriteContents[requestKey];

  @override
  Future<void> approveWrite(AcpSessionKey key, String requestKey) async {}

  @override
  Future<void> rejectWrite(AcpSessionKey key, String requestKey) async {}

  @override
  Future<void> acceptElicitation(
    AcpSessionKey key,
    String requestKey, {
    Map<String, Object?>? content,
  }) async {}

  @override
  Future<void> declineElicitation(AcpSessionKey key, String requestKey) async {
    declinedElicitations.add(requestKey);
  }

  @override
  Future<void> cancelElicitation(AcpSessionKey key, String requestKey) async {}

  @override
  void dismissAwaitingElicitation(AcpSessionKey key, String elicitationId) {}

  /// Sessions returned by [listStoredSessions]; `null` makes it throw as an
  /// agent without `session/list` does.
  List<AcpSessionInfo>? storedSessions;

  /// `(max, cwd)` of each [listStoredSessions] call.
  final List<({int max, String? cwd})> storedSessionLists = [];

  /// Archive filters passed to [listStoredSessions], in call order.
  final List<AcpSessionArchiveFilter?> storedSessionArchiveFilters = [];

  /// Each [resumeSessionInPlace] request, in order.
  final List<
    ({
      AcpSessionKey key,
      String acpSessionId,
      String? cwd,
      List<String>? additionalDirectories,
      String? title,
    })
  >
  resumesInPlace = [];

  /// `unarchiveFirst` flags passed to [resumeSessionInPlace], in call order.
  final List<bool> resumeInPlaceUnarchiveFlags = [];

  /// Result of [resumeSessionInPlace]; `null` succeeds with the requested
  /// session on the same bridge. A completer holds the load open.
  AcpSessionLaunchResult? resumeInPlaceResult;
  Completer<void>? resumeInPlaceGate;

  @override
  Future<AcpSessionListResult> listStoredSessionsPage(
    AcpSessionKey key, {
    String? cwd,
    String? cursor,
    Duration timeout = const Duration(seconds: 8),
  }) async {
    final sessions = storedSessions;
    if (sessions == null) {
      throw const AcpUnsupportedCapabilityException('session/list');
    }
    return AcpSessionListResult(sessions: sessions);
  }

  @override
  Future<List<AcpSessionInfo>> listStoredSessions(
    AcpSessionKey key, {
    required int max,
    String? cwd,
    AcpSessionArchiveFilter? archived,
    void Function()? onPageLimitReached,
    Duration timeout = const Duration(seconds: 8),
  }) async {
    storedSessionLists.add((max: max, cwd: cwd));
    storedSessionArchiveFilters.add(archived);
    final sessions = storedSessions;
    if (sessions == null) {
      throw const AcpUnsupportedCapabilityException('session/list');
    }
    return sessions.take(max).toList();
  }

  @override
  Future<AcpSessionLaunchResult> resumeSessionInPlace(
    AcpSessionKey key, {
    required String acpSessionId,
    String? cwd,
    List<String>? additionalDirectories,
    String? title,
    bool unarchiveFirst = false,
  }) async {
    resumesInPlace.add((
      key: key,
      acpSessionId: acpSessionId,
      cwd: cwd,
      additionalDirectories: additionalDirectories,
      title: title,
    ));
    resumeInPlaceUnarchiveFlags.add(unarchiveFirst);
    await resumeInPlaceGate?.future;
    return resumeInPlaceResult ??
        AcpSessionLaunchStarted(
          AcpSessionKey.of(
            hostId: key.hostId,
            providerId: key.providerId,
            bridgeId: key.bridgeId,
            acpSessionId: acpSessionId,
          ),
        );
  }

  @override
  Future<AcpRewindResult> rewindSession(
    AcpSessionKey key,
    String cursorId, {
    AcpSessionCursor? paged,
  }) async {
    rewindCursorIds.add(cursorId);
    pagedCursors.add(paged);
    return await onRewind?.call() ?? (error: null, mayHaveRemoved: true);
  }

  @override
  Future<AcpSessionLaunchResult> forkSession(
    AcpSessionKey key, {
    List<AcpSessionKey> replace = const <AcpSessionKey>[],
    String? cursorId,
    AcpSessionCursor? paged,
  }) async {
    forkCount++;
    forkCursorIds.add(cursorId);
    pagedCursors.add(paged);
    forkReplaceKeys.add(List<AcpSessionKey>.unmodifiable(replace));
    stopped.addAll(replace.map((key) => key.value));
    if (forkResults.isNotEmpty) {
      return forkResults.removeAt(0);
    }
    return const AcpSessionLaunchFailed(
      null,
      AcpSessionError(
        kind: AcpSessionErrorKind.unknown,
        message: 'Fork failed.',
      ),
    );
  }

  @override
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
    final resolvedPolicy =
        permissionPolicy ??
        (autoApprovePermissions
            ? AcpPermissionPolicy.yolo
            : AcpPermissionPolicy.ask);
    starts.add((hostId: hostId, providerId: providerId, cwd: cwd));
    startConnectionIds.add(connectionId);
    startLaunchOverrides.add(launchCommandOverride);
    startPermissionPolicies.add(resolvedPolicy);
    startAutoApprovePermissions.add(resolvedPolicy == AcpPermissionPolicy.yolo);
    startWorkspaces.add(workspace);
    startPendingHandoffContexts.add(pendingHandoffContext);
    startReplaceLists.add(List<AcpSessionKey>.of(replace));
    startStillWanted.add(stillWanted);
    startChoosers.add(chooseAuthentication);
    await _askChooser(chooseAuthentication);
    if (startGates.isNotEmpty) await startGates.removeAt(0).future;
    final setup = startSetupState;
    if (setup != null) {
      // The bridge exists: the session is tracked while the agent sets it up.
      emit(AcpSessionManagerState(sessions: [..._current.sessions, setup]));
      onSessionPublished?.call(setup.key);
      await startSetupGate?.future;
    }
    return startNewSessionResults.isNotEmpty
        ? startNewSessionResults.removeAt(0)
        : startNewSessionResult;
  }

  @override
  void clearPendingHandoffContext(AcpSessionKey key) {
    clearedPendingHandoffKeys.add(key);
    final updated = [
      for (final session in _current.sessions)
        if (session.key == key)
          session.copyWith(clearPendingHandoffContext: true)
        else
          session,
    ];
    emit(AcpSessionManagerState(sessions: updated));
  }

  Future<void> _askChooser(AcpAuthenticationChooser? chooser) async {
    final request = authenticationRequest;
    if (chooser == null || request == null) return;
    authenticationRequest = null;
    authenticationChoices.add(await chooser(request));
  }

  /// Outcomes of deferred Continue handoffs in the test.
  final resumeDecisions = <bool>[];
  final reconnectConnectionIds = <int?>[];
  final windowBindings = <(AcpSessionKey, int)>[];

  @override
  void bindWindowConnection(AcpSessionKey key, int connectionId) {
    windowBindings.add((key, connectionId));
  }

  @override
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
  }) async {
    reconnectConnectionIds.add(connectionId);
    reconnectPermissionPolicies.add(
      permissionPolicy ??
          (autoApprovePermissions
              ? AcpPermissionPolicy.yolo
              : AcpPermissionPolicy.ask),
    );
    reconnectStillWanted.add(stillWanted);
    reconnectTakeOvers.add(takeOver);
    reconnectWorkspaces.add(workspace);
    reconnectChoosers.add(chooseAuthentication);
    await _askChooser(chooseAuthentication);
    reconnectSelectOnSuccess.add(selectOnSuccess);
    reconnectUserInitiated.add(verifyResume != null);
    reconnectReplaceKeys.add(List<AcpSessionKey>.unmodifiable(replace));
    reconnectKnownBridges.add(knownRemoteBridge);
    reconnects.add((
      hostId: hostId,
      providerId: providerId,
      bridgeId: bridgeId,
      acpSessionId: acpSessionId,
      cwd: cwd,
    ));
    if (reconnectOutcomes[bridgeId] case final outcome?) return outcome.future;
    final result = reconnectSessionResults.isNotEmpty
        ? reconnectSessionResults.removeAt(0)
        : reconnectSessionResult;
    final resumedState = reconnectSessionState;
    if (resumedState != null && result is AcpSessionLaunchStarted) {
      emit(AcpSessionManagerState(sessions: [resumedState]));
      onResumeReady?.call(({required committed}) async {
        resumeDecisions.add(committed);
      });
    }
    return result;
  }

  @override
  Future<void> setConfigOption(
    AcpSessionKey key, {
    required String configId,
    required Object value,
  }) async {
    configOptionSets.add((configId, value));
    if (setConfigOptionError case final error?) throw error;
  }

  @override
  Future<AcpPromptResult> prompt(
    AcpSessionKey key,
    List<AcpContentBlock> content, {
    void Function(String localMessageId)? onQueued,
  }) async {
    sentPrompts.add(List<AcpContentBlock>.of(content));
    sentPromptKeys.add(key);
    final error = promptError;
    if (error != null) {
      // ignore: only_throw_errors
      throw error;
    }
    return AcpPromptResult(stopReason: promptStopReason);
  }

  /// Calls to [cancelQueuedPrompt], in order.
  final List<String> cancelledQueuedIds = <String>[];

  /// Calls to [replaceQueuedPrompt], in order.
  final List<({String id, List<AcpContentBlock> content})> replacedQueued =
      <({String id, List<AcpContentBlock> content})>[];

  void _updateSession(
    AcpSessionKey key,
    AcpSessionState Function(AcpSessionState current) transform,
  ) {
    final sessions = [
      for (final session in _current.sessions)
        if (session.key == key) transform(session) else session,
    ];
    emit(
      AcpSessionManagerState(
        sessions: sessions,
        selectedKey: _current.selectedKey,
      ),
    );
  }

  @override
  bool cancelQueuedPrompt(AcpSessionKey key, String localMessageId) {
    final session = _current.byKeyValue(key.value);
    if (session == null) return false;
    final remaining = [
      for (final prompt in session.timeline.queuedPrompts)
        if (prompt.messageId != localMessageId) prompt,
    ];
    if (remaining.length == session.timeline.queuedPrompts.length) return false;
    cancelledQueuedIds.add(localMessageId);
    _updateSession(
      key,
      (s) => s.copyWith(
        clearEditingQueuedMessageId: s.editingQueuedMessageId == localMessageId,
        timeline: AcpTimeline(
          entries: s.timeline.entries,
          queuedPrompts: remaining,
          overflowed: s.timeline.overflowed,
          source: s.timeline.source,
          cursors: s.timeline.cursors,
          childLabels: s.timeline.childLabels,
          terminals: s.timeline.terminals,
        ),
      ),
    );
    return true;
  }

  @override
  List<AcpContentBlock>? beginEditingQueuedPrompt(
    AcpSessionKey key,
    String localMessageId,
  ) {
    final session = _current.byKeyValue(key.value);
    if (session == null) return null;
    AcpMessageEntry? target;
    for (final prompt in session.timeline.queuedPrompts) {
      if (prompt.messageId == localMessageId) {
        target = prompt;
        break;
      }
    }
    if (target == null) return null;
    _updateSession(
      key,
      (s) => s.copyWith(editingQueuedMessageId: localMessageId),
    );
    return target.content;
  }

  @override
  void endEditingQueuedPrompt(AcpSessionKey key, String localMessageId) {
    final session = _current.byKeyValue(key.value);
    if (session == null || session.editingQueuedMessageId != localMessageId) {
      return;
    }
    _updateSession(key, (s) => s.copyWith(clearEditingQueuedMessageId: true));
  }

  @override
  bool replaceQueuedPrompt(
    AcpSessionKey key,
    String localMessageId,
    List<AcpContentBlock> content,
  ) {
    final session = _current.byKeyValue(key.value);
    if (session == null) return false;
    var found = false;
    final snapshot = List<AcpContentBlock>.of(content);
    final updated = [
      for (final prompt in session.timeline.queuedPrompts)
        if (prompt.messageId == localMessageId)
          () {
            found = true;
            return AcpMessageEntry(
              role: prompt.role,
              order: prompt.order,
              messageId: prompt.messageId,
              queued: true,
              startedAt: prompt.startedAt,
              content: snapshot,
            );
          }()
        else
          prompt,
    ];
    if (!found) return false;
    replacedQueued.add((id: localMessageId, content: snapshot));
    _updateSession(
      key,
      (s) => s.copyWith(
        clearEditingQueuedMessageId: s.editingQueuedMessageId == localMessageId,
        timeline: AcpTimeline(
          entries: s.timeline.entries,
          queuedPrompts: updated,
          overflowed: s.timeline.overflowed,
          source: s.timeline.source,
          cursors: s.timeline.cursors,
          childLabels: s.timeline.childLabels,
          terminals: s.timeline.terminals,
        ),
      ),
    );
    return true;
  }

  @override
  Future<void> setPermissionPolicy(
    AcpSessionKey key,
    AcpPermissionPolicy policy,
  ) async {
    permissionPolicySets.add(policy);
    autoApprovePermissionSets.add(policy == AcpPermissionPolicy.yolo);
  }

  @override
  Future<void> setAutoApprovePermissions(
    AcpSessionKey key, {
    required bool enabled,
  }) => setPermissionPolicy(
    key,
    enabled ? AcpPermissionPolicy.yolo : AcpPermissionPolicy.ask,
  );

  @override
  Future<void> cancelToolCall(AcpSessionKey key, String toolCallId) async {
    cancelledToolCalls.add((key, toolCallId));
  }

  @override
  Future<void> cancelTerminal(AcpSessionKey key, String terminalId) async {
    cancelledTerminals.add((key, terminalId));
  }

  @override
  Future<void> setMode(AcpSessionKey key, String modeId) async {
    modeSets.add(modeId);
  }

  @override
  Future<void> setModel(AcpSessionKey key, String modelId) async {
    modelSets.add(modelId);
  }

  @override
  Future<AcpSessionError?> authenticateSession(
    AcpSessionKey key,
    AcpAuthMethod method, {
    AcpRequestCancellation? cancellation,
    void Function(AcpAuthBrowserLaunch launch)? onBrowserLaunch,
  }) async {
    authenticatedMethodIds.add(method.id);
    await authenticateSessionGate?.future;
    return authenticateSessionError;
  }

  @override
  AcpTerminalAuthLaunch? terminalAuthenticationLaunch(
    AcpSessionKey key,
    AcpAuthMethod method,
  ) => terminalLaunch;

  /// Keys passed to [stopUnusedBridge], in call order.
  final List<String> stoppedUnusedBridges = <String>[];

  @override
  Future<void> stopUnusedBridge(
    AcpSessionKey key, {
    bool Function()? stillWanted,
  }) async {
    if (stillWanted?.call() == false) return;
    stoppedUnusedBridges.add(key.value);
  }

  /// Sessions restarted through [restartAfterSignIn].
  final List<String> restartedAfterSignIn = <String>[];

  /// Detailed calls made to [restartAfterSignIn], including [requireRestart].
  final List<({String key, bool requireRestart})> restartAfterSignInCalls = [];

  /// Optional custom handler for [restartAfterSignIn].
  Future<AcpSessionLaunchResult> Function(
    AcpSessionKey key, {
    bool requireRestart,
  })?
  onRestartAfterSignIn;

  @override
  Future<AcpSessionLaunchResult> restartAfterSignIn(
    AcpSessionKey key, {
    bool requireRestart = false,
  }) async {
    restartedAfterSignIn.add(key.value);
    restartAfterSignInCalls.add((
      key: key.value,
      requireRestart: requireRestart,
    ));
    final handler = onRestartAfterSignIn;
    if (handler != null) {
      return handler(key, requireRestart: requireRestart);
    }
    return AcpSessionLaunchStarted(key);
  }

  /// Sessions refreshed through [refreshAuthStatus].
  final List<String> refreshedAuthKeys = <String>[];

  /// Optional custom handler for [refreshAuthStatus].
  Future<AcpAuthStatus?> Function(AcpSessionKey key)? onRefreshAuthStatus;

  /// Default result returned by [refreshAuthStatus] when [onRefreshAuthStatus]
  /// is null.
  AcpAuthStatus? refreshAuthResult;

  /// Optional gate holding [refreshAuthStatus] until completed.
  Completer<void>? refreshAuthGate;

  @override
  Future<AcpAuthStatus?> refreshAuthStatus(
    AcpSessionKey key, {
    Duration? waitForChange,
  }) async {
    refreshedAuthKeys.add(key.value);
    final gate = refreshAuthGate;
    if (gate != null) await gate.future;
    final handler = onRefreshAuthStatus;
    if (handler != null) return handler(key);
    return refreshAuthResult;
  }

  /// Sessions refreshed through [refreshQuota].
  final List<String> refreshedQuotaKeys = <String>[];

  @override
  Future<void> refreshQuota(AcpSessionKey key) async {
    refreshedQuotaKeys.add(key.value);
  }

  @override
  Future<AcpSessionError?> logout(AcpSessionKey key) async {
    loggedOut.add(key.value);
    return null;
  }

  /// `(key value, title)` of each [renameSession] call.
  final List<(String, String)> renames = <(String, String)>[];

  /// Error returned by [renameSession]; `null` succeeds with the title.
  AcpSessionError? renameError;

  @override
  Future<AcpSessionError?> renameSession(
    AcpSessionKey key,
    String title,
  ) async {
    renames.add((key.value, title));
    return renameError;
  }

  /// Answers for [sessionStatus], by ACP session id; others are `null`.
  Map<String, AcpSessionStatus> sessionStatuses = <String, AcpSessionStatus>{};

  /// `(bridgeId, acpSessionId)` of each [sessionStatus] call.
  final List<(String, String)> sessionStatusQueries = <(String, String)>[];

  @override
  Future<AcpSessionStatus?> sessionStatus({
    required int hostId,
    required String bridgeId,
    required String acpSessionId,
    Duration timeout = const Duration(seconds: 5),
  }) async {
    sessionStatusQueries.add((bridgeId, acpSessionId));
    return sessionStatuses[acpSessionId];
  }

  /// Answer of [newSessionOptions]; `null` means no running agent can say.
  AcpSessionOptions? newSessionOptionsResult;

  /// When set, [newSessionOptions] fails with it.
  Exception? newSessionOptionsError;

  /// `(hostId, providerId, cwd)` of each [newSessionOptions] call.
  final List<({int hostId, String providerId, String cwd})>
  newSessionOptionsQueries = [];

  @override
  Future<AcpSessionOptions?> newSessionOptions({
    required int hostId,
    required String providerId,
    required String cwd,
    Duration timeout = const Duration(seconds: 20),
  }) async {
    newSessionOptionsQueries.add((
      hostId: hostId,
      providerId: providerId,
      cwd: cwd,
    ));
    if (newSessionOptionsError case final error?) throw error;
    return newSessionOptionsResult;
  }

  @override
  Future<void> dispose() async {
    await _emitter.close();
    await _stops.close();
    await _rekeys.close();
  }
}

/// Builds a stable session key for tests.
AcpSessionKey fakeAcpKey({
  int hostId = 1,
  String providerId = 'builtin:copilot-cli',
  String bridgeId = 'bridge-1',
  String acpSessionId = 'session-1',
}) => AcpSessionKey.of(
  hostId: hostId,
  providerId: providerId,
  bridgeId: bridgeId,
  acpSessionId: acpSessionId,
);

/// Builds an in-memory session state for tests.
AcpSessionState fakeAcpSession({
  AcpSessionKey? key,
  String providerLabel = 'Copilot CLI',
  String cwd = '/home/dev/project',
  AcpConnectionStatus status = AcpConnectionStatus.ready,
  String? title,
  DateTime? lastActivityAt,
  AcpAgentCapabilities? capabilities,
  List<AcpSessionConfigOption> configOptions = const <AcpSessionConfigOption>[],
  AcpSessionModeState? modeState,
  AcpModelState? modelState,
  AcpPromptStatus promptStatus = AcpPromptStatus.idle,
  List<AcpPlanEntry> plan = const <AcpPlanEntry>[],
  List<AcpPendingPermission> pendingPermissions =
      const <AcpPendingPermission>[],
  List<AcpPendingWrite> pendingWrites = const <AcpPendingWrite>[],
  List<AcpSessionElicitation> pendingElicitations =
      const <AcpSessionElicitation>[],
  List<AcpAwaitingElicitation> awaitingElicitations =
      const <AcpAwaitingElicitation>[],
  AcpTimeline timeline = const AcpTimeline.empty(),
  List<AcpAuthMethod> authMethods = const <AcpAuthMethod>[],
  List<AcpAvailableCommand> availableCommands = const <AcpAvailableCommand>[],
  AcpSessionError? error,
}) {
  final now = lastActivityAt ?? DateTime(2026);
  return AcpSessionState(
    key: key ?? fakeAcpKey(),
    providerLabel: providerLabel,
    cwd: cwd,
    status: status,
    createdAt: DateTime(2025),
    lastActivityAt: now,
    title: title,
    initialization: capabilities == null && authMethods.isEmpty
        ? null
        : AcpInitializeResult(
            protocolVersion: 1,
            agentCapabilities: capabilities ?? const AcpAgentCapabilities(),
            authMethods: authMethods,
          ),
    authMethods: authMethods,
    pendingAuthentication: status == AcpConnectionStatus.authenticationRequired,
    error: error,
    configOptions: configOptions,
    modeState: modeState,
    modelState: modelState,
    promptStatus: promptStatus,
    plan: plan,
    pendingPermissions: pendingPermissions,
    pendingWrites: pendingWrites,
    pendingElicitations: pendingElicitations,
    awaitingElicitations: awaitingElicitations,
    availableCommands: availableCommands,
    timeline: timeline,
  );
}

/// Agent capabilities advertising session fork/delete support.
AcpAgentCapabilities fakeAcpForkCapabilities() => const AcpAgentCapabilities(
  session: AcpSessionCapabilities(fork: true, delete: true),
);

/// Builds an agent message timeline entry.
AcpTimeline fakeAcpTimeline(String agentText) => AcpTimeline(
  entries: [
    AcpMessageEntry(
      order: 0,
      role: AcpMessageRole.agent,
      content: [AcpTextContent(agentText)],
    ),
  ],
);
