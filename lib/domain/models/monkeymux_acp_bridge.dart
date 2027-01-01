import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import 'acp_permission_policy.dart';

final _bridgeIdPattern = RegExp(r'^[a-f0-9]{32}$');

/// Returns whether [bridgeId] is a valid opaque MonkeyMux ACP identifier.
bool isValidMonkeyMuxAcpBridgeId(String bridgeId) =>
    _bridgeIdPattern.hasMatch(bridgeId);

/// Protocol version spoken by the persistent MonkeyMux ACP bridge.
const monkeyMuxAcpBridgeProtocolVersion = 1;

/// Maximum encoded size of one bridge or ACP NDJSON frame.
const monkeyMuxAcpBridgeMaxFrameBytes = 20 * 1024 * 1024;

/// Bridge hello capability: the bridge reports who holds the input lease and
/// accepts a request to take it over.
const monkeyMuxAcpWriterLeaseCapability = 'writer_lease';

/// Bridge hello capability: clients that list it attach to a chat together.
/// Each receives the agent's output and may write, instead of one holding
/// the input lease and the rest being turned away.
const monkeyMuxAcpSharedAttachCapability = 'shared_attach';

/// Capability a bridge advertises when it keeps each session's queue of
/// prompts and sends from it, and a client when it queues prompts there.
const monkeyMuxAcpSharedQueueCapability = 'shared_queue';

/// Capability a bridge advertises when it sends the earlier part of a
/// conversation in pages, and a client when it asks for them. The attach then
/// brings only the end of a long conversation.
const monkeyMuxAcpHistoryPagesCapability = 'history_pages';

/// Capability a bridge advertises when it can send the end of a conversation as
/// a rewind left it. A chat asks for that when the rewind went back to before
/// what it has.
const monkeyMuxAcpHistoryRewindsCapability = 'history_rewinds';

/// Helper failure message for a locked Cursor Agent login keychain.
///
/// Mirrors `errCursorAgentKeychainLocked` in `remote/monkeymux/acp_bridge.go`;
/// the two must stay identical until the helper reports a structured code.
const monkeyMuxCursorKeychainLockedMessage =
    'Cursor Agent login keychain is locked';

/// State of the ACP provider process retained by MonkeyMux.
enum MonkeyMuxAcpProviderState {
  /// The provider is starting.
  starting,

  /// The provider is running.
  running,

  /// The provider exited.
  exited,

  /// The bridge was explicitly stopped.
  stopped,

  /// The provider emitted invalid ACP protocol data.
  protocolError,

  /// A newer helper returned an unrecognized state.
  unknown,
}

/// Safe, versioned metadata returned by the MonkeyMux ACP bridge.
@immutable
final class MonkeyMuxAcpBridgeMetadata {
  /// Creates bridge metadata.
  const MonkeyMuxAcpBridgeMetadata({
    required this.id,
    required this.provider,
    required this.commandHash,
    required this.state,
    required this.clientCount,
    required this.pendingRequestCount,
    required this.inFlightTurnCount,
    required this.lastActivity,
    required this.startedAt,
    required this.nextSequence,
    this.providerId,
    this.sessionId,
    this.openSessionIds = const {},
    this.recoveryPending = false,
    this.recoveryMode,
    this.drainingExit = false,
    this.sessionTitle,
    this.cwd,
    this.pendingPermissionCount,
    this.pendingInputCount,
    this.permissionSessionRef,
    this.inputSessionRef,
    this.activeSubagentCount = 0,
    this.inFlightSessionRefs,
    this.promptedSessionRefs,
    this.writer,
    this.permissionPolicy,
  });

  /// Opaque bridge identifier.
  final String id;

  /// Stable ACP provider identifier, when supplied by a current helper.
  final String? providerId;

  /// The helper restarted this adapter but has yet to load its saved chat.
  final bool recoveryPending;

  /// Provider mode to restore on the first load, or after that loader
  /// disconnected before it could finish setting the mode.
  final String? recoveryMode;

  /// Most recent setup on the bridge. It can belong to a sibling fork.
  final String? sessionId;

  /// Bounded additional session references reported by MonkeyMux. This list
  /// is not exhaustive, especially when every client has disconnected.
  final Set<String> openSessionIds;

  /// Evidence for joining a running turn without asking the agent to load it.
  bool reportsSession(String id) {
    if (sessionId == id) return true;
    final bytes = utf8.encode(id);
    final digest = sha256.convert(bytes).toString();
    return openSessionIds.contains(
          bytes.length > 256 ? 'sha256:$digest' : id,
        ) ||
        (inFlightSessionRefs?.contains(digest) ?? false);
  }

  /// Latest bounded ACP session title captured from session info or rename
  /// traffic, when reported by a current helper.
  final String? sessionTitle;

  /// Remote working directory retained for reconnecting the session.
  final String? cwd;

  /// Provider display label retained by the helper.
  final String provider;

  /// SHA-256 hash of the approved provider command.
  final String commandHash;

  /// The provider has exited but its final frames are still being delivered.
  final bool drainingExit;

  /// Current provider process state.
  final MonkeyMuxAcpProviderState state;

  /// Number of attached bridge clients.
  final int clientCount;

  /// Number of pending provider-to-client requests.
  final int pendingRequestCount;

  /// How many of [pendingRequestCount] are permission requests
  /// (`session/request_permission`), when the helper reports request kinds.
  ///
  /// Null, like [pendingInputCount], when the bridge cannot say: one started
  /// by a helper that predates request kinds.
  final int? pendingPermissionCount;

  /// How many of [pendingRequestCount] are questions (`elicitation/create`),
  /// when the helper reports request kinds.
  final int? pendingInputCount;

  /// Session references for the oldest permission and question. Each is the
  /// SHA-256 of the owning session ID, when known to the helper.
  final String? permissionSessionRef;

  /// Owner of the oldest pending question.
  final String? inputSessionRef;

  /// Opaque reference used for decisions and in-flight turns on a bridge.
  static String sessionRef(String id) =>
      sha256.convert(utf8.encode(id)).toString();

  /// Number of in-flight client-to-provider requests.
  final int inFlightTurnCount;

  /// The sessions [inFlightTurnCount] counts a request or a turn for, each
  /// as the hex SHA-256 of its ID. Null when the helper does not say: it
  /// predates the list, or the sessions are too many to list.
  final Set<String>? inFlightSessionRefs;

  /// Whether a request or a turn is in flight for [sessionId]. A bridge can
  /// run several chats, and one that does not list its busy sessions
  /// answers for them all.
  bool hasTurnInFlightFor(String sessionId) {
    final refs = inFlightSessionRefs;
    if (refs == null) return inFlightTurnCount > 0;
    return refs.contains(sessionRef(sessionId));
  }

  /// The sessions whose agent works on a prompt, and their subagents, named
  /// like [inFlightSessionRefs]. Null when there are none, or when the bridge
  /// predates the list.
  final Set<String>? promptedSessionRefs;

  /// Whether the agent works on a prompt in [sessionId]. The bridge sends the
  /// answer that ends it to every client.
  bool worksOnPromptFor(String sessionId) =>
      promptedSessionRefs?.contains(sessionRef(sessionId)) ?? false;

  /// Number of child sessions the agent last reported `running` or
  /// `requires_action` in a `subagent_update`, which keep working after the
  /// prompt that started them returned. Zero from a helper that predates it.
  final int activeSubagentCount;

  /// Last safe bridge activity timestamp.
  final DateTime lastActivity;

  /// Provider start timestamp.
  final DateTime startedAt;

  /// Latest sequence allocated by the bridge.
  final int nextSequence;

  /// Client holding the input lease, when a lease-aware helper reports one.
  final MonkeyMuxAcpLeaseHolder? writer;

  /// Effective permission policy configured on the bridge for its active
  /// session, when reported by a current helper.
  final AcpPermissionPolicy? permissionPolicy;
}

/// The client holding a bridge's input lease, as listed by the helper.
@immutable
final class MonkeyMuxAcpLeaseHolder {
  /// Creates a lease holder description.
  const MonkeyMuxAcpLeaseHolder({
    required this.lastActiveAt,
    required this.stale,
    this.label,
    this.shared = false,
  });

  /// Short device description that client supplied, if any.
  final String? label;

  /// Local time of the holder's last input.
  final DateTime lastActiveAt;

  /// Whether the holder has been silent long enough that the next attach
  /// takes the lease without asking.
  final bool stale;

  /// Whether the holder shares the chat: this device attaches beside it and
  /// both can write, so there is nothing to take over.
  final bool shared;
}

/// Result of starting a persistent bridge.
@immutable
final class MonkeyMuxAcpBridgeStartResult {
  /// Creates a bridge start result.
  const MonkeyMuxAcpBridgeStartResult({
    required this.bridgeId,
    this.windowId,
    this.existing = false,
  });

  /// Opaque identifier allocated by MonkeyMux.
  final String bridgeId;

  /// Real MonkeyMux window that owns this bridge, when created in a workspace.
  final String? windowId;

  /// Whether the bridge was already running the session the start named,
  /// so nothing was started: an agent another device began. One process
  /// runs a session, and this device joins it.
  final bool existing;
}

/// Connection lifecycle exposed separately from raw ACP bytes.
enum MonkeyMuxAcpTransportStatus {
  /// Opening the first SSH bridge channel.
  connecting,

  /// Attached as the bridge's writer.
  connected,

  /// Waiting to retry a temporarily detached SSH channel.
  reconnecting,

  /// The provider exited.
  providerExited,

  /// The transport encountered a terminal failure.
  failed,

  /// The local transport was explicitly closed.
  closed,

  /// Another client holds the bridge's input lease, so this transport closed
  /// without sending anything. See [MonkeyMuxAcpTransportState.writer].
  heldElsewhere,
}

/// The client that holds a bridge's input lease, as seen by one that does not.
@immutable
final class MonkeyMuxAcpRemoteWriter {
  /// Creates a remote writer description.
  const MonkeyMuxAcpRemoteWriter({
    required this.lastActiveAt,
    required this.leaseLost,
    this.label,
  });

  /// Short device description that client supplied, such as `iPad`, or null
  /// when it gave none (an older MonkeySSH).
  final String? label;

  /// Local time of the writer's last input, derived from the bridge's idle
  /// count so it needs no clock agreement with the host.
  final DateTime lastActiveAt;

  /// Whether this client held the lease until the writer took it.
  final bool leaseLost;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MonkeyMuxAcpRemoteWriter &&
          label == other.label &&
          lastActiveAt == other.lastActiveAt &&
          leaseLost == other.leaseLost;

  @override
  int get hashCode => Object.hash(label, lastActiveAt, leaseLost);
}

/// Typed transport state that never contains ACP payloads or launch data.
@immutable
final class MonkeyMuxAcpTransportState {
  /// Creates a transport state update.
  const MonkeyMuxAcpTransportState({
    required this.status,
    required this.bridgeId,
    required this.lastDeliveredSequence,
    this.attempt = 0,
    this.providerState,
    this.exitCode,
    this.retainedFrom,
    this.writer,
  });

  /// Current local connection status.
  final MonkeyMuxAcpTransportStatus status;

  /// Opaque bridge identifier.
  final String bridgeId;

  /// Latest bridge event sequence delivered and acknowledged by the transport.
  final int lastDeliveredSequence;

  /// Consecutive reconnect attempt, when reconnecting.
  final int attempt;

  /// Current remote provider state, when known.
  final MonkeyMuxAcpProviderState? providerState;

  /// Provider exit code, when supplied by the helper.
  final int? exitCode;

  /// Oldest retained sequence after replay overflow.
  final int? retainedFrom;

  /// Client holding the input lease, when [status] is
  /// [MonkeyMuxAcpTransportStatus.heldElsewhere].
  final MonkeyMuxAcpRemoteWriter? writer;
}

/// Stable categories for bridge service and transport failures.
enum MonkeyMuxAcpBridgeErrorKind {
  /// A bridge identifier was malformed.
  invalidBridgeId,

  /// Provider launch configuration was invalid or oversized.
  invalidLaunch,

  /// The helper could not be installed or launched.
  helperUnavailable,

  /// A helper command failed or returned no response.
  helperProcess,

  /// A bridge frame exceeded its limit.
  frameTooLarge,

  /// A frame was not valid UTF-8, NDJSON, or bridge protocol data.
  invalidFrame,

  /// The helper uses an incompatible bridge protocol version.
  unsupportedVersion,

  /// Safe bridge metadata was invalid or oversized.
  invalidMetadata,

  /// Another attached client owns provider input.
  nonWriter,

  /// Requested replay data is no longer retained.
  replayOverflow,

  /// Sequenced output contained an unexplained gap.
  sequenceGap,

  /// The provider is no longer accepting input.
  providerUnavailable,

  /// Cursor Agent cannot read credentials because the macOS keychain is locked.
  keychainLocked,

  /// The provider process exited.
  providerExited,

  /// The remote bridge and provider did not finish stopping in time.
  stopTimeout,

  /// The SSH channel detached or could not reconnect.
  sshChannel,

  /// The operation was attempted after local close.
  closed,

  /// The MonkeyMux server answered a start with a refusal; see
  /// [MonkeyMuxAcpBridgeException.startRefusal].
  startRefused,
}

/// Why the MonkeyMux server refused to start an agent, as far as its answer
/// says. Coarse on purpose: diagnostics log the name.
enum MonkeyMuxAcpStartRefusal {
  /// The folder the agent was to start in is not on the host.
  workingDirectory,

  /// The provider's label, identifier or command was rejected.
  launchRejected,

  /// The agent's process or its bridge did not start.
  providerStart,

  /// The server timed out waiting for the bridge to listen.
  bridgeTimeout,

  /// The agent started but the server could not make its window.
  windowCreate,

  /// Another device is starting an agent for the same session.
  sessionBusy,

  /// A reason this app does not know.
  other,
}

/// The failure for a start the MonkeyMux server refused with
/// [helperMessage].
///
/// The messages mirror the errors `start_acp_bridge` answers with in
/// `remote/monkeymux` (`validateAcpLaunch`, `startAcpBridgeInProcess`,
/// `startAcpBridgeAsync`, `errAcpSessionStartBusy`); the helper has no
/// structured code for them yet. Its text is never kept: it can name paths.
MonkeyMuxAcpBridgeException monkeyMuxAcpStartRefused(String helperMessage) {
  final message = helperMessage.trim();
  if (message == monkeyMuxCursorKeychainLockedMessage) {
    return const MonkeyMuxAcpBridgeException(
      MonkeyMuxAcpBridgeErrorKind.keychainLocked,
      'The agent needs the Mac login keychain unlocked.',
    );
  }
  final refusal = switch (message) {
    'working directory is unavailable' || 'working directory is required' =>
      MonkeyMuxAcpStartRefusal.workingDirectory,
    'provider label is required' ||
    'approved provider command is required' ||
    'provider id is invalid' => MonkeyMuxAcpStartRefusal.launchRejected,
    'unable to allocate ACP bridge' ||
    'unable to start ACP provider' ||
    'ACP bridge stopped before startup' =>
      MonkeyMuxAcpStartRefusal.providerStart,
    'ACP bridge did not start' => MonkeyMuxAcpStartRefusal.bridgeTimeout,
    'unable to create native agent window' =>
      MonkeyMuxAcpStartRefusal.windowCreate,
    'this session is still starting on another device' =>
      MonkeyMuxAcpStartRefusal.sessionBusy,
    _ => MonkeyMuxAcpStartRefusal.other,
  };
  return MonkeyMuxAcpBridgeException(
    MonkeyMuxAcpBridgeErrorKind.startRefused,
    'The MonkeyMux server refused to start the agent.',
    startRefusal: refusal,
  );
}

/// Typed bridge failure with a safe, payload-free message.
final class MonkeyMuxAcpBridgeException implements Exception {
  /// Creates a bridge failure.
  const MonkeyMuxAcpBridgeException(
    this.kind,
    this.message, {
    this.startRefusal,
  });

  /// Stable error category.
  final MonkeyMuxAcpBridgeErrorKind kind;

  /// Why the server refused, for [MonkeyMuxAcpBridgeErrorKind.startRefused].
  final MonkeyMuxAcpStartRefusal? startRefusal;

  /// Safe human-readable description.
  final String message;

  @override
  String toString() => 'MonkeyMux ACP bridge error: $message';
}
