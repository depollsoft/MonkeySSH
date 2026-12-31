import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';

import 'acp_active_model.dart';
import 'acp_background_work.dart';
import 'acp_elicitation.dart';
import 'acp_handoff.dart';
import 'acp_permission_policy.dart';
import 'acp_protocol.dart';
import 'acp_quota.dart';
import 'acp_session_keys.dart';
import 'acp_timeline.dart';
import 'acp_updates.dart';
import 'acp_usage_limit.dart';
import 'mcp_ui.dart';
import 'monkeymux_acp_bridge.dart';

/// High-level connection status of an ACP session as seen by the local app.
enum AcpConnectionStatus {
  /// No bridge/transport work has begun yet.
  idle,

  /// Starting or attaching to the remote bridge transport.
  connecting,

  /// The transport is up; the ACP `initialize`/session handshake is running.
  initializing,

  /// The agent requires authentication before a session can be used.
  authenticationRequired,

  /// The session is fully established and interactive.
  ready,

  /// The transport temporarily detached and is retrying.
  reconnecting,

  /// The session is intentionally detached locally; the remote bridge keeps
  /// running so it can be reconnected later.
  detached,

  /// The remote bridge could not be found or has expired.
  bridgeExpired,

  /// The remote provider process exited.
  providerExited,

  /// The session failed with a terminal error.
  failed,

  /// The session was explicitly closed and its resources released.
  closed,
}

/// Whether the host has messages from before what a chat shows here.
///
/// A long chat opens with the end of its conversation, which the bridge sends
/// by itself. The agent has the rest, and reading all of it back can take
/// minutes.
enum AcpEarlierMessages {
  /// The chat has all there is, as far as this device knows.
  none,

  /// The agent may have earlier messages, which are loaded when asked for.
  onHost,

  /// They were asked for, and are not here yet.
  loading,
}

/// Why a session is [AcpConnectionStatus.detached].
enum AcpDetachReason {
  /// The user detached it.
  user,

  /// The app locked.
  authLock,

  /// The SSH connection to its host ended.
  connectionLost,
}

/// Status of the current prompt turn for a session.
enum AcpPromptStatus {
  /// No prompt turn is in flight.
  idle,

  /// A prompt is being submitted.
  sending,

  /// The agent is streaming a response.
  streaming,

  /// A cancellation has been requested for the active turn.
  cancelling,
}

/// Stable, content-free error categories surfaced for an ACP session.
enum AcpSessionErrorKind {
  /// The remote bridge is unavailable or could not be installed.
  bridgeUnavailable,

  /// The remote bridge expired or no longer exists.
  bridgeExpired,

  /// The remote provider process exited unexpectedly.
  providerExited,

  /// The provider requires authentication that has not been completed.
  authenticationRequired,

  /// The provider cannot read credentials because the host keychain is locked.
  keychainLocked,

  /// A requested ACP capability is not advertised by the agent.
  unsupportedCapability,

  /// A custom agent's current command has not been approved for launch.
  commandNotApproved,

  /// The SSH transport failed or could not reconnect.
  transport,

  /// The bridge's bounded replay buffer overflowed, so some earlier history
  /// could not be replayed.
  ///
  /// This is a non-fatal warning: the session remains usable and can continue,
  /// but the missing portion cannot be restored in the current view. It is
  /// never a fatal transport failure.
  replayOverflow,

  /// The live provider retained the session but could not replay its earlier
  /// messages into this client view.
  ///
  /// This is non-fatal. New prompts still target the existing remote session.
  historyUnavailable,

  /// The ACP protocol was violated by the peer.
  protocol,

  /// A request exceeded its deadline.
  timeout,

  /// A request was cancelled, by the user or by the agent (JSON-RPC
  /// `-32800`). Not a failure of the session itself.
  cancelled,

  /// An otherwise uncategorized failure.
  unknown;

  /// Whether this error blocks session setup or prompts until the user signs
  /// in or unlocks credentials on the host.
  bool get requiresAuthentication =>
      this == authenticationRequired || this == keychainLocked;
}

/// A safe, content-free error surfaced for an ACP session.
///
/// [message] must never contain transcript content, prompts, paths, commands,
/// or any other sensitive data. It is a short, human-readable summary only.
@immutable
final class AcpSessionError {
  /// Creates a session error.
  const AcpSessionError({
    required this.kind,
    required this.message,
    this.retryable = false,
    this.resetTarget,
    this.limit,
  });

  /// Provider and quota identified by a failed prompt, when applicable.
  final AcpResetTarget? resetTarget;

  /// The usage limit that stopped a prompt, when the agent reported one.
  final AcpReachedLimit? limit;

  /// Stable error category.
  final AcpSessionErrorKind kind;

  /// Short, safe description.
  final String message;

  /// Whether retrying the same operation may recover without user action.
  final bool retryable;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpSessionError &&
          kind == other.kind &&
          message == other.message &&
          retryable == other.retryable &&
          resetTarget == other.resetTarget &&
          limit == other.limit;

  @override
  int get hashCode => Object.hash(kind, message, retryable, resetTarget, limit);

  @override
  String toString() => 'AcpSessionError(${kind.name})';
}

/// A permission request awaiting a user decision.
///
/// Holds only the identifiers and choices needed to render and answer the
/// request. The tool-call content it references stays in the timeline.
@immutable
final class AcpPendingPermission {
  /// Creates a pending permission reference.
  ///
  /// [options] is defensively copied into an unmodifiable list.
  AcpPendingPermission({
    required this.requestKey,
    required this.sessionId,
    required this.toolCallId,
    required List<AcpPermissionOption> options,
    required this.requestedAt,
    this.title,
    this.description,
    this.toolKind,
    this.subject,
    this.fullSubject,
    this.isInteraction = false,
  }) : options = List<AcpPermissionOption>.unmodifiable(options);

  /// Local key that uniquely identifies this pending request within a session.
  final String requestKey;

  /// Remote ACP session identifier the request belongs to.
  final String sessionId;

  /// Tool call awaiting permission.
  final String toolCallId;

  /// Choices offered by the agent.
  final List<AcpPermissionOption> options;

  /// When the request was first observed locally.
  final DateTime requestedAt;

  /// Tool title carried by the permission request itself, when supplied.
  ///
  /// Agents may describe the tool only in the request (no earlier
  /// `tool_call`), so this is the authoritative label for the prompt.
  final String? title;

  /// Optional prompt-only description carried by ACP v2 permission requests.
  final String? description;

  /// Tool kind carried by the permission request, when supplied.
  final AcpToolKind? toolKind;

  /// One-line description of what the tool acts on (a command or path),
  /// derived from the request. Shown in the prompt only; never logged.
  final String? subject;

  /// Unabridged command or path that the tool acts on, when longer or
  /// multiline. Shown only when the user expands the prompt; never logged.
  final String? fullSubject;

  /// Whether this request is an `interaction_*` user-input question rather
  /// than a tool approval.
  final bool isInteraction;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpPendingPermission &&
          requestKey == other.requestKey &&
          sessionId == other.sessionId &&
          toolCallId == other.toolCallId &&
          requestedAt == other.requestedAt &&
          title == other.title &&
          description == other.description &&
          toolKind == other.toolKind &&
          subject == other.subject &&
          fullSubject == other.fullSubject &&
          isInteraction == other.isInteraction &&
          const ListEquality<AcpPermissionOption>().equals(
            options,
            other.options,
          );

  @override
  int get hashCode => Object.hash(
    requestKey,
    sessionId,
    toolCallId,
    requestedAt,
    title,
    description,
    toolKind,
    subject,
    fullSubject,
    isInteraction,
    const ListEquality<AcpPermissionOption>().hash(options),
  );
}

/// A file write awaiting an explicit local approval.
///
/// Holds only enough information to prompt for approval. The full write
/// content is retained by the capability service that owns the live
/// responder, never duplicated here, and is never persisted or logged.
@immutable
final class AcpPendingWrite {
  /// Creates a pending write reference.
  const AcpPendingWrite({
    required this.requestKey,
    required this.sessionId,
    required this.path,
    required this.contentByteLength,
    required this.requestedAt,
  });

  /// Local key that uniquely identifies this pending request within a session.
  final String requestKey;

  /// Remote ACP session identifier the request belongs to.
  final String sessionId;

  /// Target remote path. Shown so a user can approve/reject with context; it
  /// is never persisted or written to diagnostics/telemetry.
  final String path;

  /// UTF-8 byte length of the pending write content (never the content).
  final int contentByteLength;

  /// When the request was first observed locally.
  final DateTime requestedAt;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpPendingWrite &&
          requestKey == other.requestKey &&
          sessionId == other.sessionId &&
          path == other.path &&
          contentByteLength == other.contentByteLength &&
          requestedAt == other.requestedAt;

  @override
  int get hashCode =>
      Object.hash(requestKey, sessionId, path, contentByteLength, requestedAt);
}

/// Last announcement for a child admitted on this connection.
///
/// `title` and `description` are the parent's labels. `canCancel` mirrors
/// the child's current `capabilities.cancel`; `stopping` is set once the user
/// asked it to stop, until it reports that it stopped.
typedef AcpChildActivity = ({
  String status,
  String? title,
  String? description,
  bool canCancel,
  bool stopping,
});

/// Live tool metadata retained independently of its transcript row.
@immutable
final class AcpLiveTool {
  /// Records a tool and any locally running terminals referenced by its content.
  AcpLiveTool({
    required this.sessionId,
    required this.status,
    required this.title,
    Iterable<String> terminalIds = const [],
    this.startedAt,
  }) : terminalIds = Set.unmodifiable(terminalIds);

  /// ACP session that owns the invocation and its terminal references.
  final String sessionId;

  /// Latest nonfinal state reported by the agent.
  final String status;

  /// Bounded label used when the original row has been trimmed.
  final String title;

  /// Attached terminal IDs that were running when content was received.
  final Set<String> terminalIds;

  /// Timestamp when this live tool was first observed by the client.
  final DateTime? startedAt;

  @override
  bool operator ==(Object other) =>
      other is AcpLiveTool &&
      sessionId == other.sessionId &&
      status == other.status &&
      title == other.title &&
      startedAt == other.startedAt &&
      const SetEquality<String>().equals(terminalIds, other.terminalIds);

  @override
  int get hashCode => Object.hash(
    sessionId,
    status,
    title,
    startedAt,
    const SetEquality<String>().hash(terminalIds),
  );
}

/// Immutable snapshot of a single ACP session's normalized state.
///
/// Everything here is either an identifier, a capability/config descriptor, a
/// coarse status, or in-memory streaming state. Transcript content lives only
/// inside [timeline], which is never logged, and saved only in the encrypted
/// copy that `AcpSavedChatStore` keeps on this device.
@immutable
final class AcpSessionState {
  /// Creates a session state snapshot.
  ///
  /// Every list field is defensively copied into an unmodifiable list so a
  /// caller can never mutate a published snapshot after construction.
  AcpSessionState({
    required this.key,
    required this.providerLabel,
    required this.cwd,
    required this.status,
    required this.createdAt,
    required this.lastActivityAt,
    this.sessionUpdatedAt,
    this.title,
    this.attached = true,
    this.restoringSession = false,
    this.detachReason,
    this.initialization,
    List<AcpAuthMethod> authMethods = const <AcpAuthMethod>[],
    this.pendingAuthentication = false,
    this.authStatus,
    this.quota,
    this.modeState,
    this.modelState,
    this.activeModel,
    List<AcpSessionConfigOption> configOptions =
        const <AcpSessionConfigOption>[],
    Set<String> deferredConfigOptionIds = const <String>{},
    AcpPermissionPolicy? permissionPolicy,
    bool autoApprovePermissions = false,
    List<AcpAvailableCommand> availableCommands = const <AcpAvailableCommand>[],
    List<AcpPlanEntry> plan = const <AcpPlanEntry>[],
    List<AcpPromptSuggestion> promptSuggestions = const <AcpPromptSuggestion>[],
    this.usage,
    this.lastTurnUsage,
    List<AcpNoticeUpdate>? notices,
    AcpNoticeUpdate? notice,
    Map<String, AcpChildActivity> childStates = const {},
    Map<String, AcpTokenUsage> childUsages = const {},
    Map<String, AcpLiveTool> liveTools = const {},
    this.backgroundWork = AcpBackgroundWork.none,
    List<AcpBackgroundWorkRef> v2BackgroundWork =
        const <AcpBackgroundWorkRef>[],
    this.lastStopReason,
    this.activeTurnToken = 0,
    this.steeringMessageId,
    this.editingQueuedMessageId,
    this.promptStatus = AcpPromptStatus.idle,
    List<AcpPendingPermission> pendingPermissions =
        const <AcpPendingPermission>[],
    List<AcpPendingWrite> pendingWrites = const <AcpPendingWrite>[],
    List<AcpSessionElicitation> pendingElicitations =
        const <AcpSessionElicitation>[],
    List<AcpAwaitingElicitation> awaitingElicitations =
        const <AcpAwaitingElicitation>[],
    List<McpUiModelContext> mcpUiModelContexts = const <McpUiModelContext>[],
    this.transportState,
    this.pendingHandoffContext,
    this.handoffContextResetAfterOrder,
    this.error,
    this.warning,
    this.earlierMessages = AcpEarlierMessages.none,
    this.timeline = const AcpTimeline.empty(),
  }) : permissionPolicy =
           permissionPolicy ??
           (autoApprovePermissions
               ? AcpPermissionPolicy.yolo
               : AcpPermissionPolicy.ask),
       notices = List<AcpNoticeUpdate>.unmodifiable(
         notices ??
             (notice == null
                 ? const <AcpNoticeUpdate>[]
                 : <AcpNoticeUpdate>[notice]),
       ),
       childStates = Map.unmodifiable(childStates),
       childUsages = Map.unmodifiable(childUsages),
       liveTools = Map.unmodifiable(liveTools),
       v2BackgroundWork = List<AcpBackgroundWorkRef>.unmodifiable(
         v2BackgroundWork,
       ),
       authMethods = List<AcpAuthMethod>.unmodifiable(authMethods),
       configOptions = List<AcpSessionConfigOption>.unmodifiable(configOptions),
       deferredConfigOptionIds = Set<String>.unmodifiable(
         deferredConfigOptionIds,
       ),
       availableCommands = List<AcpAvailableCommand>.unmodifiable(
         availableCommands,
       ),
       plan = List<AcpPlanEntry>.unmodifiable(plan),
       promptSuggestions = List<AcpPromptSuggestion>.unmodifiable(
         promptSuggestions,
       ),
       pendingPermissions = List<AcpPendingPermission>.unmodifiable(
         pendingPermissions,
       ),
       pendingWrites = List<AcpPendingWrite>.unmodifiable(pendingWrites),
       pendingElicitations = List<AcpSessionElicitation>.unmodifiable(
         pendingElicitations,
       ),
       awaitingElicitations = List<AcpAwaitingElicitation>.unmodifiable(
         awaitingElicitations,
       ),
       mcpUiModelContexts = List<McpUiModelContext>.unmodifiable(
         mcpUiModelContexts,
       );

  /// Stable composite identity of this session.
  final AcpSessionKey key;

  /// Provider display label.
  final String providerLabel;

  /// Working directory the session launched into.
  final String cwd;

  /// Optional session title reported by the agent.
  final String? title;

  /// High-level connection status.
  final AcpConnectionStatus status;

  /// Whether a local client is currently attached to the remote bridge.
  final bool attached;

  /// Whether setup of an existing session is still in progress, including
  /// transport retries before the restored conversation is published.
  final bool restoringSession;

  /// Why the session was last detached locally. Cleared once it is ready
  /// again; null for a read-only view of a chat another device holds.
  final AcpDetachReason? detachReason;

  /// When the session was first created locally.
  final DateTime createdAt;

  /// Most recent local activity timestamp.
  final DateTime lastActivityAt;

  /// Optional agent-reported session update timestamp from
  /// `session_info_update.updatedAt`, kept separate from [lastActivityAt].
  final DateTime? sessionUpdatedAt;

  /// Most recent successful ACP initialization result, if any.
  final AcpInitializeResult? initialization;

  /// Authentication methods advertised by the agent.
  final List<AcpAuthMethod> authMethods;

  /// Whether the agent still requires authentication before use.
  final bool pendingAuthentication;

  /// The agent's latest sign-in state (unstable `auth/status`), when it
  /// reports one. Accounts are user data: display them, never log them.
  final AcpAuthStatus? authStatus;

  /// The account's usage limits (unstable `quota/status`), or null while the
  /// agent reports none. Account data: display it, never log it.
  final AcpQuotaSnapshot? quota;

  /// Latest legacy mode state, if reported.
  final AcpSessionModeState? modeState;

  /// Latest legacy model state, if reported.
  final AcpModelState? modelState;

  /// Model currently in use by the running turn, or by the most recent turn
  /// when idle. Null before a turn has started or history has been loaded.
  final AcpActiveModel? activeModel;

  /// Latest generic session configuration options.
  final List<AcpSessionConfigOption> configOptions;

  /// The options in [configOptions] whose value the user chose while a turn
  /// ran and the agent has not reported yet. An agent can accept such a
  /// change and apply it when the turn ends, so the running turn still uses
  /// the old value.
  final Set<String> deferredConfigOptionIds;

  /// Local permission policy for this session (`ask`, `autoAcceptEdits`, or
  /// `yolo`).
  final AcpPermissionPolicy permissionPolicy;

  /// Whether MonkeySSH auto-approves all supported requests for this session
  /// (`permissionPolicy == AcpPermissionPolicy.yolo`).
  bool get autoApprovePermissions =>
      permissionPolicy == AcpPermissionPolicy.yolo;

  /// Latest available slash commands.
  final List<AcpAvailableCommand> availableCommands;

  /// Latest execution plan entries.
  final List<AcpPlanEntry> plan;

  /// Prompts the agent predicts the user sends next, most likely first.
  ///
  /// Each `prompt_suggestions_update` on the root session replaces the list,
  /// and an empty one withdraws it. Never part of the history.
  final List<AcpPromptSuggestion> promptSuggestions;

  /// Undismissed live advisories in arrival order (bounded).
  final List<AcpNoticeUpdate> notices;

  /// Oldest undismissed live advisory, or `null` when none are queued.
  AcpNoticeUpdate? get notice => notices.isEmpty ? null : notices.first;

  /// Activity confirmed by child announcements on the current connection.
  final Map<String, AcpChildActivity> childStates;

  /// Per-child token usage reported on subagent `idle` states (unstable
  /// `Usage`), keyed by child session id.
  final Map<String, AcpTokenUsage> childUsages;

  /// Nonfinal tool statuses confirmed live, keyed by the scoped tool ID.
  final Map<String, AcpLiveTool> liveTools;

  /// Background commands, watches and unprompted output confirmed live.
  final AcpBackgroundWork backgroundWork;

  /// Active background work items reported by ACP v2 `state_update`.
  final List<AcpBackgroundWorkRef> v2BackgroundWork;

  /// Latest usage/context update.
  final AcpUsageUpdate? usage;

  /// Token usage summary from the most recent completed turn (ACP v1/v2).
  final AcpTokenUsage? lastTurnUsage;

  /// Stop reason of the most recent completed prompt turn.
  final AcpStopReason? lastStopReason;

  /// Current prompt turn status.
  final AcpPromptStatus promptStatus;

  /// Monotonic token identifying the active prompt turn on this session.
  final int activeTurnToken;

  /// Local prompt awaiting a steering acknowledgement, if any.
  final String? steeringMessageId;

  /// Local queued prompt currently open for editing in the composer, if any.
  final String? editingQueuedMessageId;

  /// Whether a queued message can steer the active turn.
  ///
  /// Agents advertising `_session/steering`, speaking ACP v2, Copilot CLI, and
  /// Antigravity accept steering without `session/cancel`; other initialized
  /// agents interrupt the active turn with `session/cancel` and send the
  /// steered message next.
  bool get canSteerQueuedPrompt =>
      attached &&
      status == AcpConnectionStatus.ready &&
      promptStatus == AcpPromptStatus.streaming &&
      steeringMessageId == null &&
      pendingHandoffContext == null &&
      initialization != null;

  /// Permission requests awaiting a user decision.
  final List<AcpPendingPermission> pendingPermissions;

  /// File write requests awaiting a user decision.
  final List<AcpPendingWrite> pendingWrites;

  /// Agent requests for user input (`elicitation/create`) awaiting a
  /// decision, including request-scoped ones shared by every session on this
  /// bridge attachment.
  final List<AcpSessionElicitation> pendingElicitations;

  /// Accepted URL elicitations the user is finishing in a browser.
  final List<AcpAwaitingElicitation> awaitingElicitations;

  /// Active per-app MCP UI model-context entries waiting to accompany the next
  /// prompt turn.
  final List<McpUiModelContext> mcpUiModelContexts;

  /// Latest transport state, when connected through a MonkeyMux bridge.
  final MonkeyMuxAcpTransportState? transportState;

  /// Context carried over from a previous agent chat, waiting to accompany the
  /// first task prompt sent to this session, including a Codex skill.
  final AcpPendingHandoffContext? pendingHandoffContext;

  /// Highest timeline entry `order` included in the most recent successful
  /// fresh-conversation reset command (`/clear`, `/new`, `/reset`).
  ///
  /// Handing off to another agent skips timeline entries at or before this
  /// boundary so cleared conversation history is not carried forward.
  final int? handoffContextResetAfterOrder;

  /// Latest fatal, safe error surfaced for this session, if any.
  final AcpSessionError? error;

  /// Latest non-fatal warning surfaced for this session, if any.
  ///
  /// Kept separate from [error] so a recoverable condition — such as a bridge
  /// replay-buffer overflow — is never conflated with a fatal transport
  /// failure. The session remains usable while a warning is present.
  final AcpSessionError? warning;

  /// Whether [timeline] starts later than the conversation does.
  final AcpEarlierMessages earlierMessages;

  /// In-memory normalized conversation timeline.
  final AcpTimeline timeline;

  /// Agent capabilities negotiated during initialization.
  AcpAgentCapabilities get capabilities =>
      initialization?.agentCapabilities ?? const AcpAgentCapabilities();

  /// Whether the session is currently live and locally attached.
  ///
  /// Live sessions are the ones counted by the concurrency policy. A detached,
  /// failed, expired, exited, or closed session is not live even though its
  /// remote bridge may still be running.
  bool get isLive =>
      attached &&
      switch (status) {
        AcpConnectionStatus.idle ||
        AcpConnectionStatus.connecting ||
        AcpConnectionStatus.initializing ||
        AcpConnectionStatus.authenticationRequired ||
        AcpConnectionStatus.ready ||
        AcpConnectionStatus.reconnecting => true,
        AcpConnectionStatus.detached ||
        AcpConnectionStatus.bridgeExpired ||
        AcpConnectionStatus.providerExited ||
        AcpConnectionStatus.failed ||
        AcpConnectionStatus.closed => false,
      };

  /// Whether this is a new session the agent is still setting up, so a prompt
  /// sent now waits in the session's queue and runs once it is ready.
  ///
  /// Such a session has no ACP session id until `session/new` answers.
  bool get queuesPromptsDuringSetup =>
      attached &&
      key.acpSessionId.isEmpty &&
      switch (status) {
        AcpConnectionStatus.idle ||
        AcpConnectionStatus.connecting ||
        AcpConnectionStatus.initializing => true,
        _ => false,
      };

  /// The device holding this session's input while this view is read-only,
  /// or null when this device can send.
  MonkeyMuxAcpRemoteWriter? get remoteWriter =>
      !attached &&
          transportState?.status == MonkeyMuxAcpTransportStatus.heldElsewhere
      ? transportState?.writer
      : null;

  /// Whether this tracked session still represents an open persistent mux
  /// window, even when its local ACP transport is parked.
  ///
  /// Detached sessions keep their remote MonkeyMux bridge/provider alive and
  /// remain switchable. Terminal bridge/provider states are no longer windows.
  bool get isOpenMuxWindow => switch (status) {
    AcpConnectionStatus.idle ||
    AcpConnectionStatus.connecting ||
    AcpConnectionStatus.initializing ||
    AcpConnectionStatus.authenticationRequired ||
    AcpConnectionStatus.ready ||
    AcpConnectionStatus.reconnecting ||
    AcpConnectionStatus.detached => true,
    AcpConnectionStatus.bridgeExpired ||
    AcpConnectionStatus.providerExited ||
    AcpConnectionStatus.failed ||
    AcpConnectionStatus.closed => false,
  };

  /// Failures can still describe a server window. They never create a row
  /// of their own once the server stops listing that window.
  bool get isMuxWindowCandidate =>
      isOpenMuxWindow ||
      status == AcpConnectionStatus.failed ||
      status == AcpConnectionStatus.providerExited;

  /// Returns a copy with the provided fields replaced.
  ///
  /// Nullable fields use dedicated `clear*` flags so an explicit `null` can be
  /// distinguished from "leave unchanged".
  ///
  /// [key] may be supplied to rebuild the snapshot under a new identity (for
  /// example once a brand-new session's remote id becomes known). Because this
  /// is the single copy path, changing the key can never silently drop other
  /// fields the way a hand-written field-by-field reconstruction could.
  AcpSessionState copyWith({
    AcpSessionKey? key,
    String? cwd,
    String? title,
    bool clearTitle = false,
    AcpConnectionStatus? status,
    bool? attached,
    bool? restoringSession,
    AcpDetachReason? detachReason,
    bool clearDetachReason = false,
    DateTime? lastActivityAt,
    DateTime? sessionUpdatedAt,
    bool clearSessionUpdatedAt = false,
    AcpInitializeResult? initialization,
    List<AcpAuthMethod>? authMethods,
    bool? pendingAuthentication,
    AcpAuthStatus? authStatus,
    AcpQuotaSnapshot? quota,
    bool clearQuota = false,
    AcpSessionModeState? modeState,
    AcpModelState? modelState,
    AcpActiveModel? activeModel,
    bool clearActiveModel = false,
    List<AcpSessionConfigOption>? configOptions,
    Set<String>? deferredConfigOptionIds,
    AcpPermissionPolicy? permissionPolicy,
    bool? autoApprovePermissions,
    List<AcpAvailableCommand>? availableCommands,
    List<AcpPlanEntry>? plan,
    List<AcpPromptSuggestion>? promptSuggestions,
    AcpUsageUpdate? usage,
    AcpTokenUsage? lastTurnUsage,
    bool clearLastTurnUsage = false,
    List<AcpNoticeUpdate>? notices,
    AcpNoticeUpdate? notice,
    bool clearNotice = false,
    Map<String, AcpChildActivity>? childStates,
    Map<String, AcpTokenUsage>? childUsages,
    Map<String, AcpLiveTool>? liveTools,
    AcpBackgroundWork? backgroundWork,
    List<AcpBackgroundWorkRef>? v2BackgroundWork,
    AcpStopReason? lastStopReason,
    bool clearLastStopReason = false,
    AcpPromptStatus? promptStatus,
    int? activeTurnToken,
    String? steeringMessageId,
    bool clearSteeringMessageId = false,
    String? editingQueuedMessageId,
    bool clearEditingQueuedMessageId = false,
    List<AcpPendingPermission>? pendingPermissions,
    List<AcpPendingWrite>? pendingWrites,
    List<AcpSessionElicitation>? pendingElicitations,
    List<AcpAwaitingElicitation>? awaitingElicitations,
    List<McpUiModelContext>? mcpUiModelContexts,
    MonkeyMuxAcpTransportState? transportState,
    AcpPendingHandoffContext? pendingHandoffContext,
    bool clearPendingHandoffContext = false,
    int? handoffContextResetAfterOrder,
    bool clearHandoffContextResetAfterOrder = false,
    AcpSessionError? error,
    bool clearError = false,
    AcpSessionError? warning,
    bool clearWarning = false,
    AcpEarlierMessages? earlierMessages,
    AcpTimeline? timeline,
  }) => AcpSessionState(
    key: key ?? this.key,
    providerLabel: providerLabel,
    cwd: cwd ?? this.cwd,
    title: clearTitle ? null : (title ?? this.title),
    status: status ?? this.status,
    attached: attached ?? this.attached,
    restoringSession: restoringSession ?? this.restoringSession,
    detachReason: clearDetachReason
        ? null
        : (detachReason ?? this.detachReason),
    createdAt: createdAt,
    lastActivityAt: lastActivityAt ?? this.lastActivityAt,
    sessionUpdatedAt: clearSessionUpdatedAt
        ? null
        : (sessionUpdatedAt ?? this.sessionUpdatedAt),
    initialization: initialization ?? this.initialization,
    authMethods: authMethods ?? this.authMethods,
    pendingAuthentication: pendingAuthentication ?? this.pendingAuthentication,
    authStatus: authStatus ?? this.authStatus,
    quota: clearQuota ? null : quota ?? this.quota,
    modeState: modeState ?? this.modeState,
    modelState: modelState ?? this.modelState,
    activeModel: clearActiveModel ? null : (activeModel ?? this.activeModel),
    configOptions: configOptions ?? this.configOptions,
    deferredConfigOptionIds:
        deferredConfigOptionIds ?? this.deferredConfigOptionIds,
    permissionPolicy:
        permissionPolicy ??
        (autoApprovePermissions == null
            ? this.permissionPolicy
            : (autoApprovePermissions
                  ? AcpPermissionPolicy.yolo
                  : AcpPermissionPolicy.ask)),
    availableCommands: availableCommands ?? this.availableCommands,
    plan: plan ?? this.plan,
    promptSuggestions: promptSuggestions ?? this.promptSuggestions,
    usage: usage ?? this.usage,
    lastTurnUsage: clearLastTurnUsage
        ? null
        : (lastTurnUsage ?? this.lastTurnUsage),
    childStates: childStates ?? this.childStates,
    childUsages: childUsages ?? this.childUsages,
    liveTools: liveTools ?? this.liveTools,
    backgroundWork: backgroundWork ?? this.backgroundWork,
    v2BackgroundWork: v2BackgroundWork ?? this.v2BackgroundWork,
    notices:
        notices ??
        (clearNotice
            ? const <AcpNoticeUpdate>[]
            : notice != null
            ? <AcpNoticeUpdate>[notice]
            : this.notices),
    lastStopReason: clearLastStopReason
        ? null
        : (lastStopReason ?? this.lastStopReason),
    promptStatus: promptStatus ?? this.promptStatus,
    activeTurnToken: activeTurnToken ?? this.activeTurnToken,
    steeringMessageId: clearSteeringMessageId
        ? null
        : steeringMessageId ?? this.steeringMessageId,
    editingQueuedMessageId: clearEditingQueuedMessageId
        ? null
        : editingQueuedMessageId ?? this.editingQueuedMessageId,
    pendingPermissions: pendingPermissions ?? this.pendingPermissions,
    pendingWrites: pendingWrites ?? this.pendingWrites,
    pendingElicitations: pendingElicitations ?? this.pendingElicitations,
    awaitingElicitations: awaitingElicitations ?? this.awaitingElicitations,
    mcpUiModelContexts: mcpUiModelContexts ?? this.mcpUiModelContexts,
    transportState: transportState ?? this.transportState,
    pendingHandoffContext: clearPendingHandoffContext
        ? null
        : (pendingHandoffContext ?? this.pendingHandoffContext),
    handoffContextResetAfterOrder: clearHandoffContextResetAfterOrder
        ? null
        : (handoffContextResetAfterOrder ?? this.handoffContextResetAfterOrder),
    error: clearError ? null : (error ?? this.error),
    warning: clearWarning ? null : (warning ?? this.warning),
    earlierMessages: earlierMessages ?? this.earlierMessages,
    timeline: timeline ?? this.timeline,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpSessionState &&
          key == other.key &&
          providerLabel == other.providerLabel &&
          cwd == other.cwd &&
          title == other.title &&
          status == other.status &&
          attached == other.attached &&
          restoringSession == other.restoringSession &&
          detachReason == other.detachReason &&
          createdAt == other.createdAt &&
          lastActivityAt == other.lastActivityAt &&
          sessionUpdatedAt == other.sessionUpdatedAt &&
          initialization == other.initialization &&
          pendingAuthentication == other.pendingAuthentication &&
          authStatus == other.authStatus &&
          quota == other.quota &&
          modeState == other.modeState &&
          modelState == other.modelState &&
          activeModel == other.activeModel &&
          permissionPolicy == other.permissionPolicy &&
          const ListEquality<AcpNoticeUpdate>().equals(
            notices,
            other.notices,
          ) &&
          const MapEquality<String, AcpChildActivity>().equals(
            childStates,
            other.childStates,
          ) &&
          const MapEquality<String, AcpTokenUsage>().equals(
            childUsages,
            other.childUsages,
          ) &&
          const MapEquality<String, AcpLiveTool>().equals(
            liveTools,
            other.liveTools,
          ) &&
          backgroundWork == other.backgroundWork &&
          const ListEquality<AcpBackgroundWorkRef>().equals(
            v2BackgroundWork,
            other.v2BackgroundWork,
          ) &&
          usage == other.usage &&
          lastTurnUsage == other.lastTurnUsage &&
          lastStopReason == other.lastStopReason &&
          promptStatus == other.promptStatus &&
          activeTurnToken == other.activeTurnToken &&
          steeringMessageId == other.steeringMessageId &&
          editingQueuedMessageId == other.editingQueuedMessageId &&
          transportState == other.transportState &&
          pendingHandoffContext == other.pendingHandoffContext &&
          handoffContextResetAfterOrder ==
              other.handoffContextResetAfterOrder &&
          error == other.error &&
          warning == other.warning &&
          earlierMessages == other.earlierMessages &&
          timeline == other.timeline &&
          const ListEquality<AcpAuthMethod>().equals(
            authMethods,
            other.authMethods,
          ) &&
          const ListEquality<AcpSessionConfigOption>().equals(
            configOptions,
            other.configOptions,
          ) &&
          const SetEquality<String>().equals(
            deferredConfigOptionIds,
            other.deferredConfigOptionIds,
          ) &&
          const ListEquality<AcpAvailableCommand>().equals(
            availableCommands,
            other.availableCommands,
          ) &&
          const ListEquality<AcpPlanEntry>().equals(plan, other.plan) &&
          const ListEquality<AcpPromptSuggestion>().equals(
            promptSuggestions,
            other.promptSuggestions,
          ) &&
          const ListEquality<AcpPendingPermission>().equals(
            pendingPermissions,
            other.pendingPermissions,
          ) &&
          const ListEquality<AcpPendingWrite>().equals(
            pendingWrites,
            other.pendingWrites,
          ) &&
          const ListEquality<AcpSessionElicitation>().equals(
            pendingElicitations,
            other.pendingElicitations,
          ) &&
          const ListEquality<AcpAwaitingElicitation>().equals(
            awaitingElicitations,
            other.awaitingElicitations,
          ) &&
          const ListEquality<McpUiModelContext>().equals(
            mcpUiModelContexts,
            other.mcpUiModelContexts,
          );

  @override
  int get hashCode => Object.hash(
    key,
    providerLabel,
    cwd,
    title,
    Object.hash(status, attached, restoringSession, earlierMessages),
    createdAt,
    lastActivityAt,
    initialization,
    pendingAuthentication,
    permissionPolicy,
    Object.hash(
      promptStatus,
      activeTurnToken,
      steeringMessageId,
      editingQueuedMessageId,
      sessionUpdatedAt,
      activeModel,
      pendingHandoffContext,
      handoffContextResetAfterOrder,
    ),
    usage,
    lastTurnUsage,
    lastStopReason,
    transportState,
    error,
    warning,
    timeline,
    Object.hash(
      const ListEquality<AcpNoticeUpdate>().hash(notices),
      detachReason,
      authStatus,
      quota,
      const MapEquality<String, AcpChildActivity>().hash(childStates),
      const MapEquality<String, AcpTokenUsage>().hash(childUsages),
      const MapEquality<String, AcpLiveTool>().hash(liveTools),
      backgroundWork,
      const ListEquality<AcpBackgroundWorkRef>().hash(v2BackgroundWork),
      const ListEquality<AcpAuthMethod>().hash(authMethods),
      const ListEquality<AcpSessionConfigOption>().hash(configOptions),
      const SetEquality<String>().hash(deferredConfigOptionIds),
      const ListEquality<AcpAvailableCommand>().hash(availableCommands),
      const ListEquality<AcpPlanEntry>().hash(plan),
      const ListEquality<AcpPromptSuggestion>().hash(promptSuggestions),
      const ListEquality<AcpPendingPermission>().hash(pendingPermissions),
      const ListEquality<AcpPendingWrite>().hash(pendingWrites),
      const ListEquality<AcpSessionElicitation>().hash(pendingElicitations),
      const ListEquality<AcpAwaitingElicitation>().hash(awaitingElicitations),
      const ListEquality<McpUiModelContext>().hash(mcpUiModelContexts),
    ),
  );
}
