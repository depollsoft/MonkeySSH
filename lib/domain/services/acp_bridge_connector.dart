import 'dart:async';

import '../models/acp_provider.dart';
import '../models/acp_writer_lease.dart';
import '../models/host_agent_features.dart';
import '../models/monkeymux_acp_bridge.dart';
import '../models/remote_multiplexer.dart';
import '../models/terminal_chat_bridge.dart';
import 'acp_client.dart';
import 'acp_client_capability_service.dart';
import 'acp_executable_probe.dart';
import 'acp_history_load_worker.dart';
import 'acp_json_rpc_connection.dart';
import 'acp_ssh_exec_transport.dart';
import 'acp_transport.dart';
import 'host_agent_features_service.dart';
import 'monkeymux_acp_bridge_service.dart';
import 'monkeymux_installer_service.dart';
import 'monkeymux_service.dart';
import 'remote_file_service.dart';
import 'ssh_exec_queue.dart';
import 'ssh_service.dart';

/// Normalizes an already-absolute working directory path into the canonical
/// remote shell path key used for workspace storage, or returns `null` when
/// [cwd] is relative (including `~`).
String? resolveTrustedAbsoluteAcpWorkingDirectory(String cwd) {
  final knownAbsolute = normalizeSftpAbsolutePath(cwd);
  if (knownAbsolute == null) return null;
  final root = sftpPathRoot(knownAbsolute);
  return remoteShellPathForSftpPath(
    knownAbsolute,
    windows: root != null && root != '/',
  );
}

/// The requested ACP working directory could not be resolved on the host.
final class AcpWorkingDirectoryException implements Exception {
  /// Creates a content-free working-directory error.
  const AcpWorkingDirectoryException();
}

/// Bundles the same-host filesystem and terminal implementations used to
/// answer ACP client-capability requests (`fs/*`, `terminal/*`).
///
/// New operations resolve the active SSH session for the same host, so these
/// bindings remain usable when a capability service survives an SSH reconnect.
final class AcpHostCapabilityBinding {
  /// Creates a capability binding.
  const AcpHostCapabilityBinding({
    required this.fileSystem,
    required this.terminalExecutor,
  });

  /// Same-host SFTP-backed filesystem.
  final AcpRemoteFileSystem fileSystem;

  /// Same-host non-PTY terminal executor.
  final AcpTerminalExecutor terminalExecutor;
}

/// A live bridge attachment: a typed ACP client plus the transport lifecycle
/// and error signals needed to drive session state.
///
/// This wraps whatever concrete transport a connector uses (in production, a
/// reconnecting MonkeyMux-over-SSH bridge transport). Closing it releases the
/// client, JSON-RPC connection, and transport deterministically.
final class AcpBridgeSession {
  /// Creates a bridge session.
  AcpBridgeSession({
    required this.client,
    required this.readStatus,
    required this.transportStates,
    required this.transportErrors,
    required Future<void> Function() onClose,
    Stream<Uri>? authBrowserUrls,
    bool Function()? skippedHistoricalReplay,
    bool Function(String sessionId)? deliveredWholeConversation,
    bool Function(String sessionId)? agentHasOpen,
    int Function(String sessionId)? replayedBytes,
    MonkeyMuxAcpBridgeMetadata? Function()? handshakeMetadata,
    int Function()? lastDeliveredSequence,
    void Function(String sessionId, {required int limitBytes})? holdNextLoad,
    void Function(int bytes)? setTailBytes,
    AcpInputDelivery Function(String sessionId)? promptDelivery,
    AcpInputDelivery Function(String sessionId, Object requestId)?
    promptDeliveryByRequestId,
    Future<void> Function()? waitForReplay,
    bool Function()? supportsAgentHandoff,
    bool Function()? sharesAttach,
    bool Function()? supportsPrivateAuthUrlPolling,
    bool Function()? isTransportConnected,
    bool Function({bool resetAttempts})? reconnectNow,
    void Function({required bool background})? setBackgroundIngest,
    void Function(Set<String> sessions)? setOpenSessions,
    bool Function()? sharesQueue,
    bool Function(Map<String, Object?> op)? sendQueueOp,
    bool Function(String sessionId)? leftEarlierMessages,
    bool Function()? pagesHistory,
    bool Function()? sendsRewoundHistory,
    Future<String> Function(Map<String, Object?> request)? requestHistory,
    this.beginHistoryLoad,
  }) : authBrowserUrls = authBrowserUrls ?? const Stream<Uri>.empty(),
       _onClose = onClose,
       _supportsAgentHandoff = supportsAgentHandoff,
       _sharesAttach = sharesAttach,
       _supportsPrivateAuthUrlPolling = supportsPrivateAuthUrlPolling,
       _isTransportConnected = isTransportConnected,
       _reconnectNow = reconnectNow,
       _skippedHistoricalReplay = skippedHistoricalReplay,
       _deliveredWholeConversation = deliveredWholeConversation,
       _agentHasOpen = agentHasOpen,
       _replayedBytes = replayedBytes,
       _handshakeMetadata = handshakeMetadata,
       _lastDeliveredSequence = lastDeliveredSequence,
       _holdNextLoad = holdNextLoad,
       _setTailBytes = setTailBytes,
       _promptDelivery = promptDelivery,
       _promptDeliveryByRequestId = promptDeliveryByRequestId,
       _waitForReplay = waitForReplay,
       _setBackgroundIngest = setBackgroundIngest,
       _setOpenSessions = setOpenSessions,
       _sharesQueue = sharesQueue,
       _sendQueueOp = sendQueueOp,
       _leftEarlierMessages = leftEarlierMessages,
       _pagesHistory = pagesHistory,
       _sendsRewoundHistory = sendsRewoundHistory,
       _requestHistory = requestHistory;

  /// Requests current bridge metadata over the attached transport.
  final Future<MonkeyMuxAcpBridgeMetadata> Function() readStatus;

  /// Typed ACP client bound to the bridge transport.
  final AcpClient client;

  /// Transport lifecycle updates (connecting, reconnecting, exited, ...).
  final Stream<MonkeyMuxAcpTransportState> transportStates;

  /// Typed bridge/transport errors, kept separate from ACP payloads.
  final Stream<MonkeyMuxAcpBridgeException> transportErrors;

  /// Validated `http(s)` sign-in URLs intercepted from the remote agent during
  /// active authentication requests. Never replayed or logged.
  final Stream<Uri> authBrowserUrls;

  final bool Function()? _skippedHistoricalReplay;
  final bool Function(String sessionId)? _deliveredWholeConversation;
  final bool Function(String sessionId)? _agentHasOpen;
  final int Function(String sessionId)? _replayedBytes;
  final MonkeyMuxAcpBridgeMetadata? Function()? _handshakeMetadata;
  final int Function()? _lastDeliveredSequence;
  final void Function(String sessionId, {required int limitBytes})?
  _holdNextLoad;
  final void Function(int bytes)? _setTailBytes;
  final AcpInputDelivery Function(String sessionId)? _promptDelivery;
  final AcpInputDelivery Function(String sessionId, Object requestId)?
  _promptDeliveryByRequestId;
  final Future<void> Function()? _waitForReplay;
  final bool Function()? _supportsAgentHandoff;
  final bool Function()? _sharesAttach;
  final bool Function()? _supportsPrivateAuthUrlPolling;
  final bool Function()? _isTransportConnected;
  final bool Function({bool resetAttempts})? _reconnectNow;

  /// Whether the bridge can serve the agent handoff tools to a session set
  /// up over this attachment. Known once the bridge has said hello.
  bool get supportsAgentHandoff => _supportsAgentHandoff?.call() ?? false;

  /// Whether other devices may be attached to this bridge at the same time,
  /// each with chats of its own. Known once the bridge has said hello.
  bool get sharesAttach => _sharesAttach?.call() ?? false;

  /// Whether sensitive auth-URL polling responses (such as `_x.ai/auth/get_url`)
  /// are delivered privately without entering bridge replay. Defaults to `true`
  /// for direct transports without a replay buffer.
  bool get supportsPrivateAuthUrlPolling =>
      _supportsPrivateAuthUrlPolling?.call() ?? true;

  /// Whether the underlying bridge transport currently has a live handshake.
  bool get isTransportConnected => _isTransportConnected?.call() ?? false;

  /// Nudges a reconnecting transport to retry immediately.
  bool reconnectNow({bool resetAttempts = false}) =>
      _reconnectNow?.call(resetAttempts: resetAttempts) ?? false;

  final void Function({required bool background})? _setBackgroundIngest;
  final void Function(Set<String> sessions)? _setOpenSessions;

  /// Says which sessions this device has open on the bridge, in place of what
  /// it said before. A bridge other devices share gives the agent's request
  /// about one chat to a device that has that chat open.
  void setOpenSessions(Set<String> sessions) =>
      _setOpenSessions?.call(sessions);

  final bool Function()? _sharesQueue;
  final bool Function(Map<String, Object?> op)? _sendQueueOp;

  /// Whether the bridge keeps each session's queue of prompts and sends from
  /// it, so every device sharing a chat shows and can change the same queue.
  /// Known once the bridge has said hello.
  bool get sharesQueue => _sharesQueue?.call() ?? false;

  /// Sends the bridge one change to a session's queue, and returns whether
  /// it was written. The bridge answers a change that carries a `ref` on
  /// [AcpClient.queueReplies].
  bool sendQueueOp(Map<String, Object?> op) => _sendQueueOp?.call(op) ?? false;

  final bool Function(String sessionId)? _leftEarlierMessages;
  final bool Function()? _pagesHistory;
  final bool Function()? _sendsRewoundHistory;
  final Future<String> Function(Map<String, Object?> request)? _requestHistory;

  /// Whether the bridge sent only the end of [sessionId]'s conversation when
  /// this attachment opened, and has what came before. Known after
  /// [waitForReplay].
  bool leftEarlierMessages(String sessionId) =>
      _leftEarlierMessages?.call(sessionId) ?? false;

  /// Whether [requestHistory] brings any part of a conversation. Known once
  /// the bridge has said hello.
  bool get pagesHistory => _pagesHistory?.call() ?? false;

  /// Whether [requestHistory] also brings the end of a conversation as a rewind
  /// left it. Known once the bridge has said hello.
  bool get sendsRewoundHistory => _sendsRewoundHistory?.call() ?? false;

  /// Asks the bridge for the list of a conversation's prompts or for a page of
  /// it. Completes with the body of its answer, and fails when the connection
  /// drops first.
  Future<String> requestHistory(Map<String, Object?> request) =>
      _requestHistory?.call(request) ??
      Future.error(
        const AcpTransportClosedException('The bridge sends no history.'),
      );

  /// Starts a worker isolate that builds a loading session's transcript, on
  /// transports that can hand their output to one.
  final AcpHistoryLoadStarter? beginHistoryLoad;

  /// Takes in bridge output as background work, in short turns that leave
  /// the UI most of each frame, or at full speed again.
  void setBackgroundIngest({required bool background}) =>
      _setBackgroundIngest?.call(background: background);

  /// Waits until buffered output from the current bridge attachment arrives.
  Future<void> waitForReplay() async => _waitForReplay?.call();

  /// Whether the prompt for [sessionId] (or specific JSON-RPC [requestId])
  /// reached the agent, once the transport found the input held by another
  /// device.
  AcpInputDelivery promptDelivery(String sessionId, {Object? requestId}) =>
      requestId != null && _promptDeliveryByRequestId != null
      ? _promptDeliveryByRequestId(sessionId, requestId)
      : _promptDelivery?.call(sessionId) ?? AcpInputDelivery.unknown;

  /// Latest bridge output sequence delivered by this logical attachment.
  int get lastDeliveredSequence => _lastDeliveredSequence?.call() ?? 0;

  /// Asks the bridge to keep the replay on the host if the next load of
  /// [sessionId] brings more than [limitBytes]. The load then brings the end
  /// of the conversation, as a new attach would, and [leftEarlierMessages]
  /// says whether there is more. Only while no other chat uses this session.
  void holdNextLoad(String sessionId, {required int limitBytes}) =>
      _holdNextLoad?.call(sessionId, limitBytes: limitBytes);

  /// Asks for a shorter end of a long conversation than the bridge sends by
  /// itself, on a fresh attach that has yet to connect.
  void setTailBytes(int bytes) => _setTailBytes?.call(bytes);

  /// Whether fresh transport attach established a remote high-water baseline
  /// instead of downloading historical bridge output.
  bool get skippedHistoricalReplay => _skippedHistoricalReplay?.call() ?? false;

  /// Whether the bridge replayed [sessionId]'s conversation from its first
  /// message when this attachment opened. Known after [waitForReplay].
  bool deliveredWholeConversation(String sessionId) =>
      _deliveredWholeConversation?.call(sessionId) ?? false;

  /// Whether the bridge said, when this attachment last connected, that the
  /// agent has [sessionId] open. Another device may have ended it since this
  /// one was attached before.
  bool agentHasOpen(String sessionId) =>
      _agentHasOpen?.call(sessionId) ?? false;

  /// How much of [sessionId]'s conversation the bridge replayed when this
  /// attachment opened, in bytes. Known after [waitForReplay], and 0 where
  /// the bridge replayed none.
  int replayedBytes(String sessionId) => _replayedBytes?.call(sessionId) ?? 0;

  /// The bridge as it described itself when this attachment last connected.
  MonkeyMuxAcpBridgeMetadata? get handshakeMetadata =>
      _handshakeMetadata?.call();

  final Future<void> Function() _onClose;
  Future<void>? _closeFuture;

  /// Releases the client, connection, and transport exactly once.
  Future<void> close() => _closeFuture ??= _onClose();
}

/// The logical connection and workspace a window was opened on. A terminal
/// can switch workspaces without changing its connection ID.
typedef AcpWindowOrigin = ({
  int connectionId,
  RemoteMuxBackend? backend,
  String? workspace,
  String? projectIdentity,
});

/// Captures the workspace at the time of a terminal action.
AcpWindowOrigin acpWindowOrigin(SshSession session) => (
  connectionId: session.connectionId,
  backend: session.remoteMuxBackend,
  workspace: session.remoteMuxSessionName,
  projectIdentity: switch (session.project) {
    final project? => projectRestoreIdentity(project, session.projectBackend),
    null => null,
  },
);

/// Abstraction over remote bridge lifecycle and ACP client construction.
///
/// The session manager depends only on this contract so it can be tested with
/// in-memory fakes and never has to construct an [SshSession] directly.
abstract interface class AcpBridgeConnector {
  /// Starts a new persistent provider bridge on [hostId] and returns its
  /// opaque identifier. If [origin] is specified the new window must
  /// belong to that connection's workspace, even on a shared SSH transport.
  ///
  /// [resumeSessionId] names the session the agent is started to load. When
  /// a bridge on the host already runs that session, nothing starts and the
  /// result names that bridge ([MonkeyMuxAcpBridgeStartResult.existing]).
  Future<MonkeyMuxAcpBridgeStartResult> startBridge({
    required int hostId,
    required String providerId,
    required String providerLabel,
    required List<String> launchArgv,
    required String cwd,
    AcpWindowOrigin? origin,
    MonkeyMuxInstallConfirmation? confirmInstall,
    String? resumeSessionId,
    bool Function()? cancelled,
  });

  /// Lists running bridges on [hostId], installing or updating MonkeyMux after
  /// [confirmInstall] approves when the current helper is unavailable.
  Future<List<MonkeyMuxAcpBridgeMetadata>> listBridges(
    int hostId, {
    MonkeyMuxInstallConfirmation? confirmInstall,
  });

  /// Resolves [cwd] to the canonical absolute path syntax expected by the
  /// provider running on [hostId].
  Future<String> resolveWorkingDirectory(
    int hostId,
    String cwd, {
    bool trustAbsolute = false,
  });

  /// Reads safe metadata for [bridgeId] on [hostId].
  Future<MonkeyMuxAcpBridgeMetadata> bridgeStatus(int hostId, String bridgeId);

  /// Explicitly stops the remote provider and bridge [bridgeId] on [hostId].
  ///
  /// When [waitForExit] is true, waits until the remote bridge and provider
  /// process have exited and released their runtime lock before returning.
  Future<void> stopBridge(
    int hostId,
    String bridgeId, {
    bool waitForExit = false,
    bool Function()? cancelled,
  });

  /// Attaches to an existing bridge, returning a live ACP client bound to a
  /// reconnecting transport.
  ///
  /// With [takeOver], the attach takes the input lease from another device
  /// that holds it.
  AcpBridgeSession connect({
    required int hostId,
    required String bridgeId,
    required String providerId,
    int lastAcknowledgedSequence = 0,
    bool takeOver = false,
  });

  /// Resolves the same-host filesystem/terminal binding used to answer ACP
  /// client-capability requests, or `null` when no capability service should
  /// be advertised (for example, no active SSH session for [hostId]).
  Future<AcpHostCapabilityBinding?> resolveCapabilityBinding(int hostId);
}

/// Releases a temporary keep-alive window opened before a legacy
/// stop-and-start bridge replacement.
///
/// When [replacementStarted] is true, the temporary window is always closed.
/// When false, it is closed only if another window still keeps the workspace
/// alive so a failed restart does not shut down the workspace.
typedef AcpLegacyRestartWorkspaceRelease = Future<void> Function({
  required bool replacementStarted,
});

/// Optional capability implemented by connectors whose host can stop a bridge
/// only when no client is attached to it.
abstract interface class AcpUnattachedBridgeStopConnector {
  /// Stops [bridgeId] on [hostId] unless a client is attached to it, and
  /// returns whether it is stopping.
  Future<bool> stopBridgeIfUnattached(int hostId, String bridgeId);
}

/// Optional capability implemented by connectors that can atomically replace a
/// live MonkeyMux workspace ACP bridge window in place without dropping the
/// workspace window count to zero. Use the originating connection throughout
/// a restart so the probe, guard, replacement and cleanup agree on a workspace.
abstract interface class AcpInPlaceBridgeReplacementConnector {
  /// Clears cached remote executable lookups for [hostId] and re-resolves
  /// approved built-in launch commands so restarts pick up newly installed
  /// binaries on both in-place replacement and stop-and-start fallback.
  Future<List<String>> resolveRestartLaunchArgv({
    required int hostId,
    required String providerId,
    required List<String> launchArgv,
    AcpWindowOrigin? origin,
  });

  /// Whether [hostId]'s active MonkeyMux workspace supports atomic in-place
  /// bridge replacement.
  Future<bool> supportsInPlaceBridgeReplacement(
    int hostId, {
    AcpWindowOrigin? origin,
  });

  /// Keeps [hostId]'s active MonkeyMux workspace alive across a legacy
  /// stop-and-start bridge replacement when the server does not support
  /// atomic in-place replacement.
  ///
  /// Returns a release callback when a temporary keep-alive window was created,
  /// or `null` when no MonkeyMux workspace is attached for [hostId].
  Future<AcpLegacyRestartWorkspaceRelease?> acquireLegacyRestartWorkspaceGuard(
    int hostId, {
    AcpWindowOrigin? origin,
    String? cwd,
  });

  /// Stops [replaceBridgeId] and starts a fresh bridge in the same workspace
  /// window slot, refreshing executable discovery when [refreshExecutable] is
  /// true so a newly installed agent binary is picked up.
  ///
  /// [resumeSessionId] names the session the new agent loads. When another
  /// device restarted the chat first, [replaceBridgeId] has already stopped
  /// and the result names the bridge that restart began
  /// ([MonkeyMuxAcpBridgeStartResult.existing]).
  Future<MonkeyMuxAcpBridgeStartResult> replaceBridge({
    required int hostId,
    required String replaceBridgeId,
    required String providerId,
    required String providerLabel,
    required List<String> launchArgv,
    required String cwd,
    AcpWindowOrigin? origin,
    MonkeyMuxInstallConfirmation? confirmInstall,
    bool refreshExecutable = true,
    String? resumeSessionId,
  });
}

/// Optional capability implemented by connectors that can atomically promote
/// a live MonkeyMux terminal agent window into a native ACP bridge in place.
abstract interface class AcpTerminalWindowPromoteConnector {
  /// Gracefully stops the CLI agent running in [windowId] and starts a
  /// persistent native ACP bridge in the same `@N` window slot.
  ///
  /// When [origin] is provided, promotion targets that exact SSH
  /// connection and workspace on [hostId].
  Future<MonkeyMuxWindowPromoteResult> promoteTerminalWindow({
    required int hostId,
    required String windowId,
    required String providerId,
    required String providerLabel,
    required List<String> launchArgv,
    required String cwd,
    AcpWindowOrigin? origin,
    MonkeyMuxInstallConfirmation? confirmInstall,
  });
}

/// Opens an independent ACP process without creating a MonkeyMux window.
abstract interface class AcpSideChatConnector {
  /// Runs the approved adapter in a short-lived SSH exec channel.
  Future<AcpClient> openSideChatClient({
    required int hostId,
    required String providerId,
    required List<String> launchArgv,
    required String cwd,
    required bool Function() cancelled,
  });
}

/// Production [AcpBridgeConnector] backed by [MonkeyMuxAcpBridgeService] and
/// the typed ACP JSON-RPC client.
final class MonkeyMuxAcpBridgeConnector
    implements
        AcpBridgeConnector,
        AcpSideChatConnector,
        AcpInPlaceBridgeReplacementConnector,
        AcpTerminalWindowPromoteConnector,
        AcpUnattachedBridgeStopConnector {
  /// Creates a connector.
  ///
  /// [sessionResolver] resolves the active [SshSession] for a saved host. It
  /// is invoked lazily so a bridge attachment can transparently reconnect
  /// through a freshly re-established SSH session. [bridgeSessionResolver]
  /// may pick a better connection for attaching to one bridge.
  MonkeyMuxAcpBridgeConnector({
    required MonkeyMuxAcpBridgeService bridgeService,
    required Future<SshSession> Function(int hostId) sessionResolver,
    Future<SshSession> Function(int connectionId)? connectionSessionResolver,
    Future<SshSession> Function(int hostId, String bridgeId)?
    bridgeSessionResolver,
    MonkeyMuxService? monkeyMux,
    Future<HostAgentFeatures> Function(int hostId)? agentFeaturesReader,
    HostOrchestratorPolicyCoordinator? orchestratorPolicyCoordinator,
    this.defaultRequestTimeout = const Duration(seconds: 60),
    this.capabilityLimits = const AcpClientCapabilityLimits(),
  }) : _bridgeService = bridgeService,
       _monkeyMux = monkeyMux,
       _sessionResolver = sessionResolver,
       _connectionSessionResolver = connectionSessionResolver,
       _bridgeSessionResolver = bridgeSessionResolver,
       _agentFeaturesReader = agentFeaturesReader,
       _orchestratorPolicyCoordinator = orchestratorPolicyCoordinator;

  final MonkeyMuxAcpBridgeService _bridgeService;
  final MonkeyMuxService? _monkeyMux;
  final Future<SshSession> Function(int hostId) _sessionResolver;
  final Future<SshSession> Function(int connectionId)?
  _connectionSessionResolver;
  final Future<SshSession> Function(int hostId, String bridgeId)?
  _bridgeSessionResolver;
  final Future<HostAgentFeatures> Function(int hostId)? _agentFeaturesReader;
  final HostOrchestratorPolicyCoordinator? _orchestratorPolicyCoordinator;

  /// Default per-request timeout applied to the ACP JSON-RPC connection.
  final Duration defaultRequestTimeout;

  /// Limits used when constructing same-host capability implementations.
  final AcpClientCapabilityLimits capabilityLimits;

  OrchestratorMcpHandshakeAcquirer? _orchestratorHandshakeAcquirer(int hostId) {
    final coordinator = _orchestratorPolicyCoordinator;
    final reader = _agentFeaturesReader;
    if (coordinator != null) {
      return () => coordinator.acquirePolicyHandshake(
        hostId,
        readFlag: reader == null
            ? null
            : () async => (await reader(hostId)).agentOrchestrator,
      );
    }
    if (reader == null) return null;
    return () async {
      try {
        return OrchestratorMcpHandshakeLease(
          enabled: (await reader(hostId)).agentOrchestrator,
        );
      } on Object {
        return OrchestratorMcpHandshakeLease.unverified();
      }
    };
  }

  @override
  Future<AcpClient> openSideChatClient({
    required int hostId,
    required String providerId,
    required List<String> launchArgv,
    required String cwd,
    required bool Function() cancelled,
  }) async {
    final session = await _sessionResolver(hostId);
    final windows = session.remoteIsWindows;
    final builtin = acpBuiltinProviderForId(providerId);
    if (windows &&
        builtin == null &&
        acpWindowsCustomLaunchProblem(
              label: providerId,
              argv: launchArgv,
              providerId: providerId,
            ) !=
            null) {
      throw const AcpProtocolException('Unsupported Windows launch');
    }
    // Reuse the parent's approved adapter without queuing a discovery probe
    // behind its own attachments. Keep mandatory compatibility checks.
    final argv =
        builtin != null &&
            (builtin.supportCheck?.failClosed ?? false) &&
            !hasVerifiedBuiltinAcpSupport(session, builtin, launchArgv.first)
        ? await resolveBuiltinAcpRestartLaunchArgv(
            session,
            builtin,
            launchArgv,
            monkeyMux: _monkeyMux,
            invalidateCache: false,
          )
        : launchArgv;
    final command = buildMonkeyMuxAcpProviderCommand(
      argv,
      isWindows: windows,
      providerId: providerId,
      workingDirectory: cwd,
    );
    final exec = await session.openSideChatChannel(
      () => openSshExec(
        session.executeWhileAuthorized(
          windows
              ? command
              : buildMonkeyMuxAcpPosixShellCommand(
                  command,
                  scriptName: 'monkeyssh-side-chat',
                ),
          cancelled,
        ),
        defaultRequestTimeout,
      ),
    );
    var requestId = 0;
    return AcpClient(
      AcpJsonRpcConnection(
        transport: AcpSshExecTransport(exec, destroyOnClose: true),
        requestIdFactory: () => ++requestId,
        defaultRequestTimeout: defaultRequestTimeout,
      ),
    );
  }

  Future<SshSession> _launchSession(
    int hostId, {
    AcpWindowOrigin? origin,
    int? exactConnectionId,
  }) async {
    final connectionId = origin?.connectionId ?? exactConnectionId;
    if (connectionId == null) return _sessionResolver(hostId);
    final session = _connectionSessionResolver == null
        ? await _sessionResolver(hostId)
        : await _connectionSessionResolver(connectionId);
    if (session.connectionId != connectionId ||
        session.hostId != hostId ||
        session.isClosing) {
      throw const MonkeyMuxAcpBridgeException(
        MonkeyMuxAcpBridgeErrorKind.helperUnavailable,
        'The originating MonkeyMux workspace connection is no longer active.',
      );
    }
    _checkOrigin(session, origin);
    return session;
  }

  void _checkOrigin(SshSession session, AcpWindowOrigin? origin) {
    if (origin != null &&
        (session.isClosing || acpWindowOrigin(session) != origin)) {
      throw const MonkeyMuxAcpBridgeException(
        MonkeyMuxAcpBridgeErrorKind.helperUnavailable,
        'The originating MonkeyMux workspace connection is no longer active.',
      );
    }
  }

  @override
  Future<MonkeyMuxAcpBridgeStartResult> startBridge({
    required int hostId,
    required String providerId,
    required String providerLabel,
    required List<String> launchArgv,
    required String cwd,
    AcpWindowOrigin? origin,
    MonkeyMuxInstallConfirmation? confirmInstall,
    String? resumeSessionId,
    bool Function()? cancelled,
  }) async {
    final session = await _launchSession(hostId, origin: origin);
    // Restoring an expired bridge can supply the default command without
    // going through the new-window executable picker.
    final builtin = acpBuiltinProviderForId(providerId);
    final command =
        builtin != null &&
            (builtin.supportCheck?.failClosed ?? false) &&
            launchArgv.firstOrNull == builtin.launchCommand.executable
        ? [
            await resolveBuiltinAcpExecutable(
              session,
              builtin,
              monkeyMux: _monkeyMux,
            ),
            ...launchArgv.skip(1),
          ]
        : launchArgv;
    _checkOrigin(session, origin);
    return _bridgeService.start(
      session: session,
      providerId: providerId,
      providerLabel: providerLabel,
      launchArgv: command,
      cwd: cwd,
      orchestratorMcpHandshake: _orchestratorHandshakeAcquirer(hostId),
      confirmInstall: confirmInstall,
      cancelled: cancelled,
      resumeSessionId: resumeSessionId,
    );
  }

  @override
  Future<List<String>> resolveRestartLaunchArgv({
    required int hostId,
    required String providerId,
    required List<String> launchArgv,
    AcpWindowOrigin? origin,
  }) async {
    final session = await _launchSession(hostId, origin: origin);
    final builtin = acpBuiltinProviderForId(providerId);
    if (builtin == null) {
      invalidateAcpRemoteExecutables(session);
      return launchArgv;
    }
    return resolveBuiltinAcpRestartLaunchArgv(
      session,
      builtin,
      launchArgv,
      monkeyMux: _monkeyMux,
    );
  }

  @override
  Future<bool> supportsInPlaceBridgeReplacement(
    int hostId, {
    AcpWindowOrigin? origin,
  }) async {
    final monkeyMux = _monkeyMux;
    if (monkeyMux == null) return false;
    try {
      final session = await _launchSession(hostId, origin: origin);
      final sessionName = MonkeyMuxService.workspaceName(session);
      if (sessionName == null) return false;
      return monkeyMux.supportsWindowRestart(session, sessionName);
    } on Object {
      return false;
    }
  }

  @override
  Future<AcpLegacyRestartWorkspaceRelease?> acquireLegacyRestartWorkspaceGuard(
    int hostId, {
    AcpWindowOrigin? origin,
    String? cwd,
  }) async {
    final monkeyMux = _monkeyMux;
    if (monkeyMux == null) return null;
    final session = await _launchSession(hostId, origin: origin);
    final sessionName = MonkeyMuxService.workspaceName(session);
    if (sessionName == null) return null;
    final keepAliveWindow = await monkeyMux.createTemporaryWindow(
      session,
      sessionName,
      workingDirectory: cwd,
    );
    final keepAliveId = keepAliveWindow?.id?.trim();
    if (keepAliveWindow == null || keepAliveId == null || keepAliveId.isEmpty) {
      return null;
    }
    var released = false;
    return ({required bool replacementStarted}) async {
      if (released) return;
      released = true;
      try {
        // The terminal may have switched while the guard was being created.
        // Use only the original SSH session, workspace and stable window ID.
        final currentSession = await _launchSession(
          hostId,
          exactConnectionId: session.connectionId,
        );
        if (!identical(currentSession, session)) return;
        if (!replacementStarted) {
          final windows = await monkeyMux.refreshWindows(
            currentSession,
            sessionName,
          );
          final hasOtherWindow = windows.any(
            (window) => window.id != keepAliveId,
          );
          if (!hasOtherWindow) {
            return;
          }
        }
        await monkeyMux.killWindow(
          currentSession,
          sessionName,
          keepAliveWindow.index,
          windowId: keepAliveId,
        );
      } on Object {
        // Best-effort cleanup of the temporary keep-alive window.
      }
    };
  }

  @override
  Future<MonkeyMuxAcpBridgeStartResult> replaceBridge({
    required int hostId,
    required String replaceBridgeId,
    required String providerId,
    required String providerLabel,
    required List<String> launchArgv,
    required String cwd,
    AcpWindowOrigin? origin,
    MonkeyMuxInstallConfirmation? confirmInstall,
    bool refreshExecutable = true,
    String? resumeSessionId,
  }) async {
    final session = await _launchSession(hostId, origin: origin);
    if (_monkeyMux == null || MonkeyMuxService.workspaceName(session) == null) {
      throw const MonkeyMuxAcpBridgeException(
        MonkeyMuxAcpBridgeErrorKind.helperUnavailable,
        'In-place ACP bridge replacement requires an active MonkeyMux '
        'workspace.',
      );
    }
    final builtin = acpBuiltinProviderForId(providerId);
    final command = builtin != null && refreshExecutable
        ? await resolveBuiltinAcpRestartLaunchArgv(
            session,
            builtin,
            launchArgv,
            monkeyMux: _monkeyMux,
          )
        : launchArgv;
    _checkOrigin(session, origin);
    return _bridgeService.start(
      session: session,
      providerId: providerId,
      providerLabel: providerLabel,
      launchArgv: command,
      cwd: cwd,
      orchestratorMcpHandshake: _orchestratorHandshakeAcquirer(hostId),
      confirmInstall: confirmInstall,
      replaceBridgeId: replaceBridgeId,
      resumeSessionId: resumeSessionId,
    );
  }

  @override
  Future<MonkeyMuxWindowPromoteResult> promoteTerminalWindow({
    required int hostId,
    required String windowId,
    required String providerId,
    required String providerLabel,
    required List<String> launchArgv,
    required String cwd,
    AcpWindowOrigin? origin,
    MonkeyMuxInstallConfirmation? confirmInstall,
  }) async {
    final session = await _launchSession(hostId, origin: origin);
    final builtin = acpBuiltinProviderForId(providerId);
    final command =
        builtin != null &&
            (builtin.supportCheck?.failClosed ?? false) &&
            launchArgv.firstOrNull == builtin.launchCommand.executable
        ? [
            await resolveBuiltinAcpExecutable(
              session,
              builtin,
              monkeyMux: _monkeyMux,
            ),
            ...launchArgv.skip(1),
          ]
        : launchArgv;
    _checkOrigin(session, origin);
    return _bridgeService.promoteWindow(
      session: session,
      windowId: windowId,
      providerId: providerId,
      providerLabel: providerLabel,
      launchArgv: command,
      cwd: cwd,
      orchestratorMcpHandshake: _orchestratorHandshakeAcquirer(hostId),
      confirmInstall: confirmInstall,
    );
  }

  @override
  Future<List<MonkeyMuxAcpBridgeMetadata>> listBridges(
    int hostId, {
    MonkeyMuxInstallConfirmation? confirmInstall,
  }) async {
    final session = await _sessionResolver(hostId);
    return _bridgeService.list(session, confirmInstall: confirmInstall);
  }

  @override
  Future<String> resolveWorkingDirectory(
    int hostId,
    String cwd, {
    bool trustAbsolute = false,
  }) async {
    final trusted = resolveTrustedAbsoluteAcpWorkingDirectory(cwd);
    if (trustAbsolute && trusted != null) {
      return trusted;
    }
    final session = await _sessionResolver(hostId);
    final sftp = await session.sftp();
    final homeDirectory = normalizeSftpAbsolutePath(await sftp.absolute('.'));
    final candidate = resolveRequestedSftpPath(
      cwd,
      workingDirectory: homeDirectory,
      homeDirectory: homeDirectory,
    );
    if (candidate == null) {
      throw const AcpWorkingDirectoryException();
    }
    final canonical = normalizeSftpAbsolutePath(await sftp.absolute(candidate));
    if (canonical == null) {
      throw const AcpWorkingDirectoryException();
    }
    final root = sftpPathRoot(canonical);
    return remoteShellPathForSftpPath(
      canonical,
      windows: session.remoteIsWindows || (root != null && root != '/'),
    );
  }

  @override
  Future<MonkeyMuxAcpBridgeMetadata> bridgeStatus(
    int hostId,
    String bridgeId,
  ) async {
    final session = await _sessionResolver(hostId);
    return _bridgeService.status(session, bridgeId);
  }

  @override
  Future<void> stopBridge(
    int hostId,
    String bridgeId, {
    bool waitForExit = false,
    bool Function()? cancelled,
  }) async {
    final session = await _sessionResolver(hostId);
    await _bridgeService.stop(
      session,
      bridgeId,
      waitForExit: waitForExit,
      cancelled: cancelled,
    );
  }

  @override
  Future<bool> stopBridgeIfUnattached(int hostId, String bridgeId) async {
    final session = await _sessionResolver(hostId);
    return _bridgeService.stopIfUnattached(session, bridgeId);
  }

  @override
  AcpBridgeSession connect({
    required int hostId,
    required String bridgeId,
    required String providerId,
    int lastAcknowledgedSequence = 0,
    bool takeOver = false,
  }) {
    // A replacement local attachment continues the same logical replay cursor.
    final transport = _bridgeService.connect(
      sessionProvider: () =>
          _bridgeSessionResolver?.call(hostId, bridgeId) ??
          _sessionResolver(hostId),
      bridgeId: bridgeId,
      providerId: providerId,
      orchestratorMcpHandshake: _orchestratorHandshakeAcquirer(hostId),
      lastAcknowledgedSequence: lastAcknowledgedSequence,
      takeOver: takeOver,
    );
    final connection = AcpJsonRpcConnection(
      transport: transport,
      defaultRequestTimeout: defaultRequestTimeout,
    );
    final client = AcpClient(connection);
    return AcpBridgeSession(
      client: client,
      readStatus: () => transport.readStatus(timeout: defaultRequestTimeout),
      transportStates: transport.states,
      transportErrors: transport.errors,
      authBrowserUrls: transport.authBrowserUrls,
      skippedHistoricalReplay: transport.didSkipHistoricalReplay,
      deliveredWholeConversation: transport.deliveredWholeConversation,
      agentHasOpen: transport.agentHasOpen,
      replayedBytes: transport.replayedBytes,
      handshakeMetadata: () => transport.handshakeMetadata,
      lastDeliveredSequence: () => transport.lastDeliveredSequence,
      holdNextLoad: transport.holdNextLoad,
      setTailBytes: (bytes) => transport.tailBytes = bytes,
      promptDelivery: transport.promptDelivery,
      promptDeliveryByRequestId: (sessionId, requestId) =>
          transport.promptDelivery(sessionId, requestId: requestId),
      waitForReplay: () =>
          transport.waitForReplay(timeout: defaultRequestTimeout),
      supportsAgentHandoff: () => transport.supportsAgentHandoff,
      sharesAttach: () => transport.sharesAttach,
      supportsPrivateAuthUrlPolling: () =>
          transport.supportsPrivateAuthUrlPolling,
      isTransportConnected: () => transport.isConnected,
      reconnectNow: transport.reconnectNow,
      setBackgroundIngest: ({required background}) =>
          transport.backgroundIngest = background,
      setOpenSessions: transport.setOpenSessions,
      sharesQueue: () => transport.sharesQueue,
      sendQueueOp: transport.sendQueueOp,
      leftEarlierMessages: transport.leftEarlierMessages,
      pagesHistory: () => transport.pagesHistory,
      sendsRewoundHistory: () => transport.sendsRewoundHistory,
      requestHistory: transport.requestHistory,
      beginHistoryLoad: transport.beginHistoryLoad,
      onClose: client.close,
    );
  }

  @override
  Future<AcpHostCapabilityBinding?> resolveCapabilityBinding(int hostId) async {
    final SshSession session;
    try {
      session = await _sessionResolver(hostId);
    } on Object {
      return null;
    }
    return AcpHostCapabilityBinding(
      fileSystem: AcpSftpRemoteFileSystem(
        () async => (await _sessionResolver(hostId)).sftp(),
      ),
      terminalExecutor: AcpSshTerminalExecutor(
        () => _sessionResolver(hostId),
        remoteIsWindows: session.remoteIsWindows,
        openTimeout: capabilityLimits.terminalOpenTimeout,
      ),
    );
  }
}
