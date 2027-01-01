import 'dart:async';
import 'dart:collection';

import '../models/acp_background_work.dart';
import '../models/acp_content.dart';
import '../models/acp_handoff.dart';
import '../models/acp_json.dart';
import '../models/acp_peer.dart';
import '../models/acp_protocol.dart';
import '../models/acp_updates.dart';
import '../models/mcp_ui.dart';
import 'acp_json_rpc_connection.dart';

export '../models/acp_updates.dart' show AcpExtensionNotification;

/// JSON-RPC error code returned by an ACP agent when the requested
/// `protocolVersion` is unsupported (`-32022`).
const int acpUnsupportedProtocolVersionErrorCode = -32022;

/// Bridge-emitted notification carrying a session's latest setup options
/// (models, modes, configOptions, availableCommands) for attaching or shared
/// clients.
const String kAcpBridgeSessionSetupMethod = 'monkeyssh/session/setup';

/// A requested operation is not advertised by the initialized ACP agent.
final class AcpUnsupportedCapabilityException implements Exception {
  /// Creates an unsupported-capability error.
  const AcpUnsupportedCapabilityException(this.capability);

  /// Missing capability.
  final String capability;

  @override
  String toString() => 'ACP capability is not available: $capability';
}

/// High-level typed ACP v1/v2 dual-stack client.
final class AcpClient {
  /// Creates a client over an active JSON-RPC connection.
  AcpClient(this.connection) {
    _serverRequests = StreamController<AcpJsonRpcServerRequest>.broadcast(
      sync: true,
      onListen: _schedulePendingServerRequestFlush,
    );
    _notificationSubscription = connection.notifications.listen(
      _handleNotification,
    );
    _serverRequestSubscription = connection.serverRequests.listen(
      _emitServerRequest,
    );
  }

  /// Underlying JSON-RPC connection.
  final AcpJsonRpcConnection connection;

  final _updates = StreamController<AcpSessionNotification>.broadcast(
    sync: true,
  );
  final _serverRequestCancellations = StreamController<AcpRequestId>.broadcast(
    sync: true,
  );
  final _elicitationCompletions = StreamController<String>.broadcast(
    sync: true,
  );
  final _mcpUiToolEvents = StreamController<McpUiToolEvent>.broadcast(
    sync: true,
  );
  final _authStatusUpdates = StreamController<AcpAuthStatus>.broadcast(
    sync: true,
  );
  final _quotaStatusUpdates = StreamController<AcpJsonMap>.broadcast(
    sync: true,
  );
  final _hostPrompts = StreamController<AcpHostPrompt>.broadcast(sync: true);
  final _peerPrompts = StreamController<AcpPeerPrompt>.broadcast(sync: true);
  final _peerPromptWithdrawals =
      StreamController<AcpPeerPromptWithdrawn>.broadcast(sync: true);
  final _sharedQueues = StreamController<AcpSharedQueue>.broadcast(sync: true);
  final _queueReplies = StreamController<AcpQueueReply>.broadcast(sync: true);
  final _queueDone = StreamController<AcpQueueDone>.broadcast(sync: true);
  // What the bridge last said waits for each session this client has open,
  // with the content of the prompts it was sent.
  final _latestSharedQueues = <String, AcpSharedQueue>{};
  static const _maxLatestSharedQueues = 64;
  final _backgroundWorkSnapshots =
      StreamController<AcpBackgroundWorkSnapshot>.broadcast(sync: true);
  AcpBackgroundWorkSnapshot? _latestBackgroundWorkSnapshot;
  final _sessionSetups = StreamController<AcpSessionSetupResult>.broadcast(
    sync: true,
  );
  final LinkedHashMap<String, AcpSessionSetupResult> _latestSessionSetups =
      LinkedHashMap<String, AcpSessionSetupResult>();
  static const _maxRetainedSessionSetups = 64;
  final _extensionNotifications =
      StreamController<AcpExtensionNotification>.broadcast(sync: true);
  // Exactly one capability router answers provider-to-client requests. Keep a
  // small, bridge-bounded pre-listener queue because pending replay can arrive
  // as soon as the transport attaches, before that router has rebound. The
  // cancellations and completions that follow a request wait in the same
  // queue, in arrival order, or a withdrawn prompt retained from an earlier
  // attachment would never be dropped.
  late final StreamController<AcpJsonRpcServerRequest> _serverRequests;
  final Queue<_RouterEvent> _pendingRouterEvents = Queue<_RouterEvent>();
  static const _maxQueuedRouterEvents = 200;
  static const _maxQueuedRouterBytes = 16 * 1024 * 1024;
  var _queuedRouterBytes = 0;
  bool _routingHeldForSetup = false;
  var _receivedRequestCount = 0;

  /// Arrival order of the most recent provider request on this connection.
  int get receivedRequestCount => _receivedRequestCount;

  /// Withdraws queued requests that preceded a child's cancellation. Requests
  /// from later turns can already be buffered when setup establishes ownership.
  void cancelBufferedSessionRequests(String sessionId, {required int through}) {
    final cancelled = <AcpJsonRpcServerRequest>[];
    _pendingRouterEvents.removeWhere((event) {
      if (event is! _ServerRequestReceived || event.sequence > through) {
        return false;
      }
      final params = event.request.params;
      if (params is! Map || params['sessionId'] != sessionId) return false;
      _queuedRouterBytes -= event.retainedBytes;
      cancelled.add(event.request);
      return true;
    });
    for (final request in cancelled) {
      if (!request.isAnswered) request.respondCancelled().ignore();
    }
  }

  /// A new bridge has no session owner until session/new returns. Hold its
  /// workspace and permission requests until initial child roots are set.
  void holdRoutingForSessionSetup() => _routingHeldForSetup = true;

  /// Releases requests buffered during setup in their original order.
  void finishSessionRoutingSetup() {
    _routingHeldForSetup = false;
    _schedulePendingServerRequestFlush();
  }

  var _pendingServerRequestFlushScheduled = false;
  late final StreamSubscription<AcpJsonRpcNotification>
  _notificationSubscription;
  late final StreamSubscription<AcpJsonRpcServerRequest>
  _serverRequestSubscription;
  AcpInitializeResult? _initialization;
  var _closed = false;

  /// Most recent successful initialization result.
  AcpInitializeResult? get initialization => _initialization;

  /// Whether the initialized agent negotiated ACP v2 wire format
  /// (`response['info'] is Map`).
  bool get isV2 => _initialization?.isV2 ?? false;

  /// Negotiated ACP protocol major version (defaults to `1` before
  /// initialization).
  int get negotiatedProtocolVersion => _initialization?.protocolVersion ?? 1;

  /// Typed `session/update` notifications.
  Stream<AcpSessionNotification> get updates => _updates.stream;

  /// Incoming server requests.
  Stream<AcpJsonRpcServerRequest> get serverRequests => _serverRequests.stream;

  /// Exact JSON-RPC ids of agent requests withdrawn with `$/cancel_request`.
  ///
  /// The connection has already answered a still-open request on this
  /// connection with `-32800`. Retained UI state for the id, possibly bound to
  /// an earlier attachment's request, must be dropped.
  Stream<AcpRequestId> get serverRequestCancellations =>
      _serverRequestCancellations.stream;

  /// Opaque ids from `elicitation/complete` notifications.
  Stream<String> get elicitationCompletions => _elicitationCompletions.stream;

  /// Unsolicited live `auth/status_update` notifications (unstable).
  ///
  /// Snapshots a MonkeyMux bridge replays on attach are dropped: they predate
  /// the attach, so query [authStatus] after attaching instead.
  Stream<AcpAuthStatus> get authStatusUpdates => _authStatusUpdates.stream;

  /// Unsolicited live `quota/status_update` snapshots (unstable), as sent.
  ///
  /// As for [authStatusUpdates], what a bridge replays on attach is dropped:
  /// ask with [quotaStatus] instead.
  Stream<AcpJsonMap> get quotaStatusUpdates => _quotaStatusUpdates.stream;

  /// Proxied MCP UI tool lifecycle notifications (`monkeyssh/mcp_ui/tool_event`).
  Stream<McpUiToolEvent> get mcpUiToolEvents => _mcpUiToolEvents.stream;

  /// Prompts the bridge sent a session itself (`monkeyssh/host/prompt`).
  Stream<AcpHostPrompt> get hostPrompts => _hostPrompts.stream;

  /// Prompts other devices sharing the chat sent (`monkeyssh/peer/prompt`).
  Stream<AcpPeerPrompt> get peerPrompts => _peerPrompts.stream;

  /// Steers from other devices that the agent declined, and their prompts
  /// and steers that it never got (`monkeyssh/peer/prompt_withdrawn`), each
  /// announced earlier on [peerPrompts].
  Stream<AcpPeerPromptWithdrawn> get peerPromptWithdrawals =>
      _peerPromptWithdrawals.stream;

  /// The prompts waiting in a session's queue on the bridge, each time the
  /// bridge says (`monkeyssh/queue`). The bridge sends a prompt's content
  /// once, so each queue here carries the content this client has been sent,
  /// and none for a prompt whose content only its sender has.
  Stream<AcpSharedQueue> get sharedQueues => _sharedQueues.stream;

  /// What the bridge last said waits for [sessionId], or `null` when it has
  /// not said. A chat that starts listening to [sharedQueues] after the
  /// bridge said so reads it here.
  AcpSharedQueue? sharedQueueFor(String sessionId) =>
      _latestSharedQueues[sessionId];

  /// The bridge's answers to this client's changes to a queue
  /// (`monkeyssh/queue/reply`).
  Stream<AcpQueueReply> get queueReplies => _queueReplies.stream;

  /// How the turns of the prompts the bridge sent from a queue ended
  /// (`monkeyssh/queue/done`).
  Stream<AcpQueueDone> get queueDone => _queueDone.stream;

  /// Live background-work snapshots primed by a running MonkeyMux bridge on
  /// attach (`monkeyssh/background_work/snapshot`).
  Stream<AcpBackgroundWorkSnapshot> get backgroundWorkSnapshots =>
      _backgroundWorkSnapshots.stream;

  /// Most recent bridge-primed background-work snapshot received on this
  /// connection, retained so controllers subscribed after attach still see it.
  AcpBackgroundWorkSnapshot? get latestBackgroundWorkSnapshot =>
      _latestBackgroundWorkSnapshot;

  /// Session setup snapshots primed or broadcast by a MonkeyMux bridge
  /// (`monkeyssh/session/setup`), carrying models, modes, config options, and
  /// available commands for sessions already established on the bridge.
  Stream<AcpSessionSetupResult> get sessionSetups => _sessionSetups.stream;

  /// Most recent bridge-primed setup snapshot received for [sessionId],
  /// retained so controllers subscribed after attach still see it.
  AcpSessionSetupResult? latestSessionSetupFor(String sessionId) =>
      sessionId.isEmpty ? null : _latestSessionSetups[sessionId];

  /// Unknown or provider-extension JSON-RPC notifications (for example
  /// `github.com/copilot/sessionEvent`, `_session/retrying`, or `mcp/message`).
  Stream<AcpExtensionNotification> get extensionNotifications =>
      _extensionNotifications.stream;

  /// Sends an outbound client->agent MCP-over-ACP `mcp/message` notification.
  Future<void> sendMcpNotification(AcpJsonMap params) =>
      connection.notify('mcp/message', params: params);

  /// Tells the bridge how agents are started for a handoff. [config] is an
  /// [AcpHandoffConfig] in its wire form.
  Future<void> configureHandoff(AcpJsonMap config) =>
      connection.notify(kAcpHandoffConfigureMethod, params: config);

  /// The capabilities [initialize] announces when given none.
  static const defaultCapabilities = AcpClientCapabilities(
    meta: <String, Object?>{
      'steering': <String, Object?>{'supported': true},
      'subagent-transcript': true,
      'terminal_output': true,
      kA2uiExtensionId: <String, Object?>{},
      kMcpUiExtensionId: <String, Object?>{
        'mimeTypes': <String>[kMcpUiHtmlMimeType],
      },
    },
  );

  /// The identity [initialize] announces when given none.
  static const defaultClientInfo = AcpImplementation(
    name: 'monkeyssh',
    title: 'MonkeySSH',
    version: '1',
  );

  /// The params of the `initialize` request [initialize] sends.
  ///
  /// When [dualStack] is true or [protocolVersion] >= 2, emits a hybrid
  /// payload carrying both v2 (`info`, `capabilities`) and v1 (`clientInfo`,
  /// `clientCapabilities`) fields.
  static AcpJsonMap initializeParams({
    int protocolVersion = 1,
    bool dualStack = false,
    AcpClientCapabilities capabilities = defaultCapabilities,
    AcpImplementation clientInfo = defaultClientInfo,
    AcpJsonMap meta = const <String, Object?>{},
  }) {
    final includeV2 = dualStack || protocolVersion >= 2;
    return <String, Object?>{
      'protocolVersion': protocolVersion,
      if (includeV2) 'info': clientInfo.toJson(),
      if (includeV2) 'capabilities': capabilities.toV2Json(),
      'clientCapabilities': capabilities.toJson(),
      'clientInfo': clientInfo.toJson(),
      if (meta.isNotEmpty) '_meta': meta,
    };
  }

  /// Initializes the ACP connection with dual-stack v2/v1 negotiation.
  ///
  /// By default sends a hybrid `initialize` request with
  /// [preferredProtocolVersion] (`2`) and both v2 (`info`/`capabilities`) and
  /// v1 (`clientInfo`/`clientCapabilities`) fields. If a strict v1-only agent
  /// rejects with `-32022` (unsupported protocol version), automatically
  /// retries once with `protocolVersion: 1`. Pass [protocolVersion]: `1` (or
  /// [dualStack]: `false`) to force pure v1 initialization.
  Future<AcpInitializeResult> initialize({
    int? protocolVersion,
    int preferredProtocolVersion = 2,
    bool dualStack = true,
    AcpClientCapabilities capabilities = defaultCapabilities,
    AcpImplementation clientInfo = defaultClientInfo,
    AcpJsonMap meta = const <String, Object?>{},
    Duration? timeout,
  }) async {
    var requestedVersion =
        protocolVersion ?? (dualStack ? preferredProtocolVersion : 1);
    final useDualStack = dualStack && requestedVersion >= 2;
    Object? result;
    try {
      result = await connection.request(
        'initialize',
        params: initializeParams(
          protocolVersion: requestedVersion,
          dualStack: useDualStack,
          capabilities: capabilities,
          clientInfo: clientInfo,
          meta: meta,
        ),
        timeout: timeout,
      );
    } on AcpRemoteException catch (error) {
      if (error.code == acpUnsupportedProtocolVersionErrorCode &&
          useDualStack &&
          requestedVersion > 1) {
        requestedVersion = 1;
        result = await connection.request(
          'initialize',
          params: initializeParams(
            capabilities: capabilities,
            clientInfo: clientInfo,
            meta: meta,
          ),
          timeout: timeout,
        );
      } else {
        rethrow;
      }
    }
    final parsed = AcpInitializeResult.fromJson(_requireObject(result));
    final versionValid = requestedVersion >= 2
        ? parsed.protocolVersion >= 1 &&
              parsed.protocolVersion <= requestedVersion
        : parsed.protocolVersion == requestedVersion;
    if (!versionValid) {
      throw AcpProtocolException(
        'Unsupported ACP protocol version ${parsed.protocolVersion}',
      );
    }
    _initialization = parsed;
    return parsed;
  }

  /// Adopts [result] from an earlier client of the same live agent process.
  ///
  /// A reattached MonkeyMux bridge keeps the agent's initialized state, so a
  /// new client must not send `initialize` again. Adopting the retained result
  /// keeps capability-gated requests such as [logout] aligned with what the
  /// agent actually advertised.
  void restoreInitialization(AcpInitializeResult result) {
    _initialization ??= result;
  }

  /// Authenticates using an advertised method (`auth/login` in v2,
  /// `authenticate` in v1).
  ///
  /// [cancellation] abandons the request and sends `$/cancel_request`, so an
  /// agent-run login flow the user gave up on can stop.
  Future<void> authenticate(
    String methodId, {
    AcpJsonMap meta = const <String, Object?>{},
    Duration? timeout,
    AcpRequestCancellation? cancellation,
  }) async {
    await connection.request(
      isV2 ? 'auth/login' : 'authenticate',
      params: <String, Object?>{
        'methodId': methodId,
        if (meta.isNotEmpty) '_meta': meta,
      },
      timeout: timeout,
      cancellation: cancellation,
    );
  }

  /// Ends the agent's authenticated state (`auth/logout` in v2, `logout` in v1)
  /// when supported.
  Future<void> logout({Duration? timeout}) async {
    _requireCapability(
      'logout',
      _initialization?.agentCapabilities.auth.logout ?? false,
    );
    await connection.request(
      isV2 ? 'auth/logout' : 'logout',
      params: const <String, Object?>{},
      timeout: timeout,
    );
  }

  /// Reads the agent's sign-in state without changing it (unstable
  /// `auth/status`, advertised as `auth.status`).
  Future<AcpAuthStatus> authStatus({Duration? timeout}) async {
    _requireCapability(
      'auth/status',
      _initialization?.agentCapabilities.auth.status ?? false,
    );
    final result = await connection.request(
      'auth/status',
      params: const <String, Object?>{},
      timeout: timeout,
    );
    return AcpAuthStatus.fromJson(_requireObject(result));
  }

  /// Reads the account's usage limits as the agent knows them (unstable
  /// `quota/status`, advertised as `quota`). Needs no session.
  Future<AcpJsonMap> quotaStatus({Duration? timeout}) async {
    _requireCapability(
      'quota/status',
      _initialization?.agentCapabilities.quota ?? false,
    );
    return _requireObject(
      await connection.request(
        'quota/status',
        params: const <String, Object?>{},
        timeout: timeout,
      ),
    );
  }

  /// Lists configurable LLM providers (unstable `providers/list`).
  Future<List<AcpProviderInfo>> listProviders({Duration? timeout}) async {
    _requireCapability(
      'providers',
      _initialization?.agentCapabilities.providers ?? false,
    );
    final result = _requireObject(
      await connection.request(
        'providers/list',
        params: const <String, Object?>{},
        timeout: timeout,
      ),
    );
    return List<AcpProviderInfo>.unmodifiable([
      for (final provider in AcpJson.objectList(
        result['providers'],
        AcpProviderInfo.fromJson,
      ))
        if (provider.providerId.isNotEmpty) provider,
    ]);
  }

  /// Routes one provider through [baseUrl] (unstable `providers/set`).
  ///
  /// [headers] usually carry credentials; callers must never log them.
  Future<void> setProvider({
    required String providerId,
    required String apiType,
    required String baseUrl,
    Map<String, String> headers = const <String, String>{},
    Duration? timeout,
  }) async {
    _requireCapability(
      'providers',
      _initialization?.agentCapabilities.providers ?? false,
    );
    await connection.request(
      'providers/set',
      params: <String, Object?>{
        'providerId': providerId,
        'apiType': apiType,
        'baseUrl': baseUrl,
        if (headers.isNotEmpty) 'headers': headers,
      },
      timeout: timeout,
    );
  }

  /// Turns one provider off (unstable `providers/disable`).
  Future<void> disableProvider(String providerId, {Duration? timeout}) async {
    _requireCapability(
      'providers',
      _initialization?.agentCapabilities.providers ?? false,
    );
    await connection.request(
      'providers/disable',
      params: <String, Object?>{'providerId': providerId},
      timeout: timeout,
    );
  }

  AcpJsonMap? _encodeSystemPrompt(
    String? instructions, {
    AcpSystemPromptMode mode = AcpSystemPromptMode.append,
  }) {
    if (instructions == null || instructions.trim().isEmpty) return null;
    _requireCapability(
      'systemPrompt',
      _initialization?.agentCapabilities.session.systemPrompt ?? true,
    );
    if (mode == AcpSystemPromptMode.override) {
      _requireCapability(
        'systemPrompt.mode.override',
        _initialization?.agentCapabilities.session.systemPromptOverride ??
            false,
      );
    }
    return {
      'mode': mode.wireValue,
      'content': [
        {'type': 'text', 'text': instructions},
      ],
    };
  }

  List<AcpJsonMap>? _initialConfigOptions(Map<String, Object> values) {
    if (values.isEmpty) return null;
    _requireCapability(
      'session/options',
      _initialization?.agentCapabilities.session.options ?? false,
    );
    return [
      for (final MapEntry(:key, :value) in values.entries)
        if (value is String || value is bool)
          {
            'configId': key,
            if (value is bool) 'type': 'boolean' else if (isV2) 'type': 'id',
            'value': value,
          },
    ];
  }

  List<AcpJsonMap> _encodeMcpServers(List<AcpJsonMap> mcpServers) {
    if (!isV2) return mcpServers;
    final encoded = <AcpJsonMap>[];
    for (final entry in mcpServers) {
      final type = AcpJson.string(entry, 'type');
      if (type == 'sse') continue;
      if (type == null) {
        encoded.add(<String, Object?>{'type': 'stdio', ...entry});
      } else {
        encoded.add(entry);
      }
    }
    return encoded;
  }

  static AcpJsonMap _mergeMeta(AcpJsonMap base, AcpJsonMap extra) {
    if (extra.isEmpty) return base;
    if (base.isEmpty) return extra;
    final merged = <String, Object?>{...base};
    for (final MapEntry(:key, :value) in extra.entries) {
      final existing = merged[key];
      if (existing is Map && value is Map) {
        merged[key] = _mergeMeta(
          AcpJson.object(existing) ?? const <String, Object?>{},
          AcpJson.object(value) ?? const <String, Object?>{},
        );
      } else {
        merged[key] = value;
      }
    }
    return merged;
  }

  /// Creates a new ACP session.
  ///
  /// [extraMeta] is merged into `_meta` alongside [meta] (for example
  /// Antigravity `_meta.antigravity.systemPrompt.append`).
  Future<AcpSessionSetupResult> newSession({
    required String cwd,
    String? instructions,
    AcpSystemPromptMode systemPromptMode = AcpSystemPromptMode.append,
    Map<String, Object> initialConfigOptions = const <String, Object>{},
    List<String> additionalDirectories = const <String>[],
    List<AcpJsonMap> mcpServers = const <AcpJsonMap>[],
    AcpJsonMap meta = const <String, Object?>{},
    AcpJsonMap extraMeta = const <String, Object?>{},
    Duration? timeout,
  }) {
    final encodedServers = _encodeMcpServers(mcpServers);
    final mergedMeta = _mergeMeta(meta, extraMeta);
    return _sessionSetupRequest('session/new', <String, Object?>{
      'cwd': cwd,
      if (!isV2 || encodedServers.isNotEmpty) 'mcpServers': encodedServers,
      'systemPrompt': ?_encodeSystemPrompt(
        instructions,
        mode: systemPromptMode,
      ),
      'configOptions': ?_initialConfigOptions(initialConfigOptions),
      if (additionalDirectories.isNotEmpty)
        'additionalDirectories': additionalDirectories,
      if (mergedMeta.isNotEmpty) '_meta': mergedMeta,
    }, timeout);
  }

  /// Lists one page of known sessions.
  Future<AcpSessionListResult> listSessions({
    String? cwd,
    String? cursor,
    AcpSessionArchiveFilter? archived,
    AcpJsonMap meta = const <String, Object?>{},
    Duration? timeout,
  }) async {
    _requireCapability(
      'session/list',
      _initialization?.agentCapabilities.session.list ?? true,
    );
    if (archived != null) {
      _requireCapability(
        'session/archive',
        _initialization?.agentCapabilities.session.archive ?? false,
      );
    }
    final result = await connection.request(
      'session/list',
      params: <String, Object?>{
        'cwd': ?cwd,
        'cursor': ?cursor,
        if (archived != null) 'archived': archived.wireValue,
        if (meta.isNotEmpty) '_meta': meta,
      },
      timeout: timeout,
    );
    return AcpSessionListResult.fromJson(_requireObject(result));
  }

  /// Loads a stored ACP session and requests history replay.
  ///
  /// In ACP v2, calls `session/resume` with `replayFrom: {'type': 'start'}`;
  /// in ACP v1, calls `session/load`. [onAnswered] runs as the agent's
  /// result is read, before any output that follows it.
  Future<AcpSessionSetupResult> loadSession({
    required String sessionId,
    required String cwd,
    String? instructions,
    AcpSystemPromptMode systemPromptMode = AcpSystemPromptMode.append,
    Map<String, Object> initialConfigOptions = const <String, Object>{},
    List<String> additionalDirectories = const <String>[],
    List<AcpJsonMap> mcpServers = const <AcpJsonMap>[],
    AcpJsonMap meta = const <String, Object?>{},
    Duration? timeout,
    void Function()? onAnswered,
  }) {
    _requireCapability(
      'session/load',
      _initialization?.agentCapabilities.loadSession ?? true,
    );
    final encodedServers = _encodeMcpServers(mcpServers);
    return _sessionSetupRequest(
      isV2 ? 'session/resume' : 'session/load',
      <String, Object?>{
        'sessionId': sessionId,
        'cwd': cwd,
        if (!isV2 || encodedServers.isNotEmpty) 'mcpServers': encodedServers,
        if (isV2) 'replayFrom': const <String, Object?>{'type': 'start'},
        'systemPrompt': ?_encodeSystemPrompt(
          instructions,
          mode: systemPromptMode,
        ),
        'configOptions': ?_initialConfigOptions(initialConfigOptions),
        if (additionalDirectories.isNotEmpty)
          'additionalDirectories': additionalDirectories,
        if (meta.isNotEmpty) '_meta': meta,
      },
      timeout,
      noTimeout: timeout == null,
      onAnswered: onAnswered,
    );
  }

  /// Resumes a stored ACP session without requiring history replay (unless
  /// [replayFrom] is supplied in ACP v2).
  Future<AcpSessionSetupResult> resumeSession({
    required String sessionId,
    required String cwd,
    AcpJsonMap? replayFrom,
    String? instructions,
    AcpSystemPromptMode systemPromptMode = AcpSystemPromptMode.append,
    Map<String, Object> initialConfigOptions = const <String, Object>{},
    List<String> additionalDirectories = const <String>[],
    List<AcpJsonMap> mcpServers = const <AcpJsonMap>[],
    AcpJsonMap meta = const <String, Object?>{},
    Duration? timeout,
  }) {
    _requireCapability(
      'session/resume',
      _initialization?.agentCapabilities.session.resume ?? true,
    );
    final encodedServers = _encodeMcpServers(mcpServers);
    return _sessionSetupRequest(
      'session/resume',
      <String, Object?>{
        'sessionId': sessionId,
        'cwd': cwd,
        if (!isV2 || encodedServers.isNotEmpty) 'mcpServers': encodedServers,
        'replayFrom': ?replayFrom,
        'systemPrompt': ?_encodeSystemPrompt(
          instructions,
          mode: systemPromptMode,
        ),
        'configOptions': ?_initialConfigOptions(initialConfigOptions),
        if (additionalDirectories.isNotEmpty)
          'additionalDirectories': additionalDirectories,
        if (meta.isNotEmpty) '_meta': meta,
      },
      timeout,
      noTimeout: timeout == null,
    );
  }

  /// Forks a session using the unstable ACP v1/v2 extension.
  ///
  /// [cursorId] forks at an agent-reported cursor instead of the end of the
  /// session; send only one whose latest `cursor_update` granted `fork`.
  Future<AcpSessionSetupResult> forkSession({
    required String sessionId,
    required String cwd,
    String? cursorId,
    String? instructions,
    AcpSystemPromptMode systemPromptMode = AcpSystemPromptMode.append,
    Map<String, Object> initialConfigOptions = const <String, Object>{},
    List<String> additionalDirectories = const <String>[],
    List<AcpJsonMap> mcpServers = const <AcpJsonMap>[],
    AcpJsonMap meta = const <String, Object?>{},
    Duration? timeout,
  }) {
    _requireCapability(
      'session/fork',
      _initialization?.agentCapabilities.session.fork ?? true,
    );
    final encodedServers = _encodeMcpServers(mcpServers);
    return _sessionSetupRequest('session/fork', <String, Object?>{
      'sessionId': sessionId,
      'cwd': cwd,
      'cursorId': ?cursorId,
      'systemPrompt': ?_encodeSystemPrompt(
        instructions,
        mode: systemPromptMode,
      ),
      'configOptions': ?_initialConfigOptions(initialConfigOptions),
      if (encodedServers.isNotEmpty) 'mcpServers': encodedServers,
      if (additionalDirectories.isNotEmpty)
        'additionalDirectories': additionalDirectories,
      if (meta.isNotEmpty) '_meta': meta,
    }, timeout);
  }

  /// Removes the history after [cursorId] from an active session (unstable
  /// `session/rewind`).
  ///
  /// Send only a cursor whose latest `cursor_update` granted `rewind`: that
  /// grant is the only sign of support. The agent cancels running work,
  /// sends `session_rewound`, and then answers. Files stay as they are.
  Future<void> rewindSession({
    required String sessionId,
    required String cursorId,
    Duration? timeout,
  }) async {
    await connection.request(
      'session/rewind',
      params: <String, Object?>{'sessionId': sessionId, 'cursorId': cursorId},
      timeout: timeout,
    );
  }

  /// Closes an active session when supported.
  Future<void> closeSession(String sessionId, {Duration? timeout}) async {
    _requireCapability(
      'session/close',
      _initialization?.agentCapabilities.session.close ?? true,
    );
    await connection.request(
      'session/close',
      params: <String, Object?>{'sessionId': sessionId},
      timeout: timeout,
    );
  }

  /// Deletes a stored session when supported.
  Future<void> deleteSession(String sessionId, {Duration? timeout}) async {
    _requireCapability(
      'session/delete',
      _initialization?.agentCapabilities.session.delete ?? true,
    );
    await connection.request(
      'session/delete',
      params: <String, Object?>{'sessionId': sessionId},
      timeout: timeout,
    );
  }

  /// Archives a stored or active session (unstable `session/archive`).
  ///
  /// If the session is active, the agent cancels ongoing work and frees
  /// resources as if `session/close` were called. Unknown sessions return
  /// JSON-RPC `-32002`.
  Future<void> archiveSession(
    String sessionId, {
    AcpJsonMap meta = const <String, Object?>{},
    Duration? timeout,
  }) async {
    _requireCapability(
      'session/archive',
      _initialization?.agentCapabilities.session.archive ?? false,
    );
    await connection.request(
      'session/archive',
      params: <String, Object?>{
        'sessionId': sessionId,
        if (meta.isNotEmpty) '_meta': meta,
      },
      timeout: timeout,
    );
  }

  /// Restores an archived session to unarchived status (unstable
  /// `session/unarchive`). Never loads or resumes the session.
  Future<void> unarchiveSession(
    String sessionId, {
    AcpJsonMap meta = const <String, Object?>{},
    Duration? timeout,
  }) async {
    _requireCapability(
      'session/unarchive',
      _initialization?.agentCapabilities.session.archive ?? false,
    );
    await connection.request(
      'session/unarchive',
      params: <String, Object?>{
        'sessionId': sessionId,
        if (meta.isNotEmpty) '_meta': meta,
      },
      timeout: timeout,
    );
  }

  /// Retitles a stored or active session (unstable `session/set_title`).
  ///
  /// Returns the title the agent stored, which may be normalized; show that
  /// instead of [title].
  Future<String> setSessionTitle(
    String sessionId,
    String title, {
    Duration? timeout,
  }) async {
    _requireCapability(
      'session/set_title',
      _initialization?.agentCapabilities.session.title ?? false,
    );
    final result = _requireObject(
      await connection.request(
        'session/set_title',
        params: <String, Object?>{'sessionId': sessionId, 'title': title},
        timeout: timeout,
      ),
    );
    return AcpJson.string(result, 'title') ?? title;
  }

  /// Reports whether the agent holds [sessionId] in memory, without side
  /// effects (unstable `session/status`).
  Future<AcpSessionStatus> sessionStatus(
    String sessionId, {
    Duration? timeout,
  }) async {
    _requireCapability(
      'session/status',
      _initialization?.agentCapabilities.session.status ?? false,
    );
    final result = _requireObject(
      await connection.request(
        'session/status',
        params: <String, Object?>{'sessionId': sessionId},
        timeout: timeout,
      ),
    );
    return AcpSessionStatus.fromWire(AcpJson.string(result, 'status'));
  }

  /// Reads the options a session would start with, without creating or
  /// resuming one (unstable `session/options`).
  ///
  /// Pass [sessionId] for a stored session's options, or neither id for a
  /// new session in [cwd].
  Future<AcpSessionOptions> sessionOptions({
    required String cwd,
    String? sessionId,
    List<String> additionalDirectories = const <String>[],
    Duration? timeout,
  }) async {
    _requireCapability(
      'session/options',
      _initialization?.agentCapabilities.session.options ?? false,
    );
    final result = await connection.request(
      'session/options',
      params: <String, Object?>{
        'cwd': cwd,
        'sessionId': ?sessionId,
        if (additionalDirectories.isNotEmpty)
          'additionalDirectories': additionalDirectories,
      },
      timeout: timeout,
    );
    return AcpSessionOptions.fromJson(_requireObject(result));
  }

  /// Sends a prompt turn. [onSent] runs once the transport has taken the
  /// request, or failed partway through writing it; a failure before it
  /// means the agent never saw the prompt.
  ///
  /// [onResponseReceived] and [onErrorReceived], when provided, run
  /// synchronously when the JSON-RPC response frame is decoded, in wire order
  /// relative to subsequent `session/update` notifications and responses in the
  /// same transport read.
  ///
  /// [maySendAgain] is asked before a prompt that a break in the network took
  /// goes out again; see [AcpJsonRpcConnection.request].
  ///
  /// In ACP v2, returns an immediate asynchronous insertion acknowledgement
  /// (`isAsyncAck == true`, optional `messageId`), while turn completion
  /// arrives on `session/update` (`state_update` with `state: "idle"`).
  Future<AcpPromptResult> prompt({
    required String sessionId,
    required List<AcpContentBlock> content,
    String? idempotencyKey,
    AcpJsonMap meta = const <String, Object?>{},
    Duration? timeout,
    void Function(AcpRequestId requestId)? onRequestId,
    void Function()? onSent,
    void Function(AcpPromptResult result)? onResponseReceived,
    void Function(Object error)? onErrorReceived,
    bool Function()? maySendAgain,
  }) async {
    final result = await connection.request(
      'session/prompt',
      params: <String, Object?>{
        'sessionId': sessionId,
        'prompt': content.map((block) => block.toJson()).toList(),
        if (isV2 && idempotencyKey != null && idempotencyKey.isNotEmpty)
          'idempotencyKey': idempotencyKey,
        if (meta.isNotEmpty) '_meta': meta,
      },
      timeout: timeout,
      // A prompt response completes only after the streamed turn settles in v1.
      // Provider/transport shutdown and explicit cancel already terminate it,
      // so the generic short control-request deadline is a false timeout here.
      noTimeout: timeout == null,
      onRequestId: onRequestId,
      onWriteStarted: onSent,
      onResult: onResponseReceived == null && onErrorReceived == null
          ? null
          : (rawResult) {
              final object = AcpJson.object(rawResult);
              if (object != null) {
                onResponseReceived?.call(
                  AcpPromptResult.fromJson(object, isV2: isV2),
                );
              } else {
                onErrorReceived?.call(
                  const AcpProtocolException(
                    'ACP response result must be an object',
                  ),
                );
              }
            },
      onError: onErrorReceived,
      maySendAgain: maySendAgain,
    );
    return AcpPromptResult.fromJson(_requireObject(result), isV2: isV2);
  }

  /// Offers input to the running turn, leaving idle fallback to the local queue.
  ///
  /// [maySendAgain] is asked as in [prompt].
  Future<AcpSteeringResult> steer({
    required String sessionId,
    required List<AcpContentBlock> content,
    required void Function() onSent,
    bool Function()? maySendAgain,
  }) async {
    _requireCapability(
      '_session/steering',
      _initialization?.supportsSteering ?? false,
    );
    final result = await connection.request(
      '_session/steering',
      params: <String, Object?>{
        'sessionId': sessionId,
        'prompt': content.map((block) => block.toJson()).toList(),
        '_meta': {
          'steering': {'idleBehavior': 'promptRequired'},
        },
      },
      onWriteStarted: onSent,
      maySendAgain: maySendAgain,
    );
    final object = _requireObject(result);
    final reason = AcpJson.string(object, 'reason');
    return switch (object['outcome']) {
      'injected' => const AcpSteeringResult(AcpSteeringOutcome.injected),
      'promptRequired' || 'failed' => AcpSteeringResult(
        AcpSteeringOutcome.declined,
        unsupported: reason == 'unsupported',
      ),
      _ => throw const AcpProtocolException('Unknown steering outcome.'),
    };
  }

  /// Cancels the active prompt turn for [sessionId].
  Future<void> cancel(String sessionId) => connection.notify(
    'session/cancel',
    params: <String, Object?>{'sessionId': sessionId},
  );

  /// Cancels one running tool call that advertised `capabilities.cancel`
  /// (ACP v2 `tool_call/cancel`).
  Future<void> cancelToolCall({
    required String sessionId,
    required String toolCallId,
    AcpJsonMap meta = const <String, Object?>{},
    Duration? timeout,
  }) async {
    await connection.request(
      'tool_call/cancel',
      params: <String, Object?>{
        'sessionId': sessionId,
        'toolCallId': toolCallId,
        if (meta.isNotEmpty) '_meta': meta,
      },
      timeout: timeout,
    );
  }

  /// Cancels one running display terminal that advertised `capabilities.cancel`
  /// (ACP v2 `terminal/cancel`).
  Future<void> cancelTerminal({
    required String sessionId,
    required String terminalId,
    AcpJsonMap meta = const <String, Object?>{},
    Duration? timeout,
  }) async {
    await connection.request(
      'terminal/cancel',
      params: <String, Object?>{
        'sessionId': sessionId,
        'terminalId': terminalId,
        if (meta.isNotEmpty) '_meta': meta,
      },
      timeout: timeout,
    );
  }

  /// Sets a generic session configuration option.
  ///
  /// In ACP v2, sends `type: "id"` for select values and `type: "boolean"` for
  /// booleans; in ACP v1, omits `type` for select values.
  Future<List<AcpSessionConfigOption>> setConfigOption({
    required String sessionId,
    required String configId,
    required Object value,
    Duration? timeout,
  }) async {
    if (value is! String && value is! bool) {
      throw ArgumentError.value(value, 'value', 'Must be a string or boolean');
    }
    final result = await connection.request(
      'session/set_config_option',
      params: <String, Object?>{
        'sessionId': sessionId,
        'configId': configId,
        if (value is bool) 'type': 'boolean' else if (isV2) 'type': 'id',
        'value': value,
      },
      timeout: timeout,
    );
    return AcpSessionSetupResult.fromJson(_requireObject(result)).configOptions;
  }

  /// Returns the provider's mode, or null for a bare acknowledgement.
  Future<String?> setMode({
    required String sessionId,
    required String modeId,
    Duration? timeout,
  }) async {
    final response = await connection.request(
      'session/set_mode',
      params: <String, Object?>{'sessionId': sessionId, 'modeId': modeId},
      timeout: timeout,
    );
    final result = AcpJson.object(response);
    if (result == null) return null;
    for (final fields in [result, AcpJson.object(result['modes'])]) {
      if (fields == null) continue;
      for (final key in ['currentModeId', 'modeId']) {
        final id = AcpJson.identifier(fields, key)?.trim();
        if (id != null && id.isNotEmpty) return id;
      }
    }
    return null;
  }

  /// Sets a provider's legacy ACP model extension.
  Future<void> setModel({
    required String sessionId,
    required String modelId,
    Duration? timeout,
  }) async {
    await connection.request(
      'session/set_model',
      params: <String, Object?>{'sessionId': sessionId, 'modelId': modelId},
      timeout: timeout,
    );
  }

  /// Reads a `ui://` or `a2ui://` resource from a proxied MCP server via the MonkeyMux
  /// bridge (`monkeyssh/mcp_ui/resources_read`) and returns the raw MCP
  /// `ReadResourceResult` object.
  Future<AcpJsonMap> readMcpUiResourceRaw({
    required String serverId,
    required String uri,
    Duration? timeout,
  }) async {
    final trimmedServerId = serverId.trim();
    final trimmedUri = uri.trim();
    if (trimmedServerId.isEmpty) {
      throw ArgumentError.value(serverId, 'serverId', 'Must be non-empty');
    }
    if (!trimmedUri.toLowerCase().startsWith(kMcpUiUriScheme) &&
        !isA2uiUri(trimmedUri)) {
      throw ArgumentError.value(
        uri,
        'uri',
        'Expected a ui:// or a2ui:// resource',
      );
    }
    final result = await connection.request(
      kMcpUiResourcesReadMethod,
      params: <String, Object?>{'serverId': trimmedServerId, 'uri': trimmedUri},
      timeout: timeout,
    );
    return _requireObject(result);
  }

  /// Reads and decodes a `ui://` or `a2ui://` resource from a proxied MCP server via
  /// `monkeyssh/mcp_ui/resources_read`.
  Future<McpUiResourcePayload> readMcpUiResource({
    required String serverId,
    required String uri,
    Duration? timeout,
  }) async {
    final raw = await readMcpUiResourceRaw(
      serverId: serverId,
      uri: uri,
      timeout: timeout,
    );
    final payload = McpUiResourcePayload.tryFromReadResult(raw);
    if (payload == null) {
      throw const AcpProtocolException(
        'MCP UI resource response did not contain a supported UI payload',
      );
    }
    return payload;
  }

  /// Invokes a tool on a proxied MCP server via `monkeyssh/mcp_ui/tools_call`,
  /// returning the raw MCP `CallToolResult` map.
  Future<Map<String, Object?>> callMcpUiTool({
    required String serverId,
    required String name,
    Map<String, Object?>? arguments,
    Duration? timeout,
  }) async {
    final trimmedServerId = serverId.trim();
    final trimmedName = name.trim();
    if (trimmedServerId.isEmpty) {
      throw ArgumentError.value(serverId, 'serverId', 'Must be non-empty');
    }
    if (trimmedName.isEmpty) {
      throw ArgumentError.value(name, 'name', 'Must be non-empty');
    }
    final result = await connection.request(
      kMcpUiToolsCallMethod,
      params: <String, Object?>{
        'serverId': trimmedServerId,
        'name': trimmedName,
        'arguments': ?arguments,
      },
      timeout: timeout,
    );
    return _requireObject(result);
  }

  /// Closes the client and its underlying connection.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await _notificationSubscription.cancel();
    await _serverRequestSubscription.cancel();
    await connection.close();
    _pendingRouterEvents.clear();
    await _updates.close();
    await _serverRequests.close();
    await _serverRequestCancellations.close();
    await _elicitationCompletions.close();
    await _mcpUiToolEvents.close();
    await _hostPrompts.close();
    await _peerPrompts.close();
    await _peerPromptWithdrawals.close();
    await _sharedQueues.close();
    await _queueReplies.close();
    await _queueDone.close();
    await _backgroundWorkSnapshots.close();
    await _sessionSetups.close();
    await _authStatusUpdates.close();
    await _quotaStatusUpdates.close();
    await _extensionNotifications.close();
  }

  Future<AcpSessionSetupResult> _sessionSetupRequest(
    String method,
    AcpJsonMap params,
    Duration? timeout, {
    bool noTimeout = false,
    void Function()? onAnswered,
  }) async {
    final result = await connection.request(
      method,
      params: params,
      timeout: timeout,
      noTimeout: noTimeout,
      onResult: onAnswered == null ? null : (_) => onAnswered(),
    );
    return AcpSessionSetupResult.fromJson(_requireObject(result));
  }

  void _handleNotification(AcpJsonRpcNotification notification) {
    switch (notification.method) {
      case acpCancelRequestMethod:
        final requestId = AcpJson.object(notification.params)?['requestId'];
        if (requestId is String || requestId is int) {
          _emitRouterEvent(_RequestCancelled(requestId!));
        }
        return;
      case 'elicitation/complete':
        final params = AcpJson.object(notification.params);
        final elicitationId = params == null
            ? null
            : AcpJson.identifier(params, 'elicitationId');
        if (elicitationId != null && elicitationId.isNotEmpty) {
          _emitRouterEvent(_ElicitationCompleted(elicitationId));
        }
        return;
      case 'auth/status_update':
        // A replayed snapshot is history from before this attach and may be
        // stale. Clients query `auth/status` after attaching instead.
        if (notification.isReplay) return;
        final params = AcpJson.object(notification.params);
        if (params != null && params['state'] is String) {
          _authStatusUpdates.add(AcpAuthStatus.fromJson(params));
        }
        return;
      case 'quota/status_update':
        if (notification.isReplay) return;
        final params = AcpJson.object(notification.params);
        if (params != null) _quotaStatusUpdates.add(params);
        return;
      case kMcpUiToolEventMethod:
        final params = AcpJson.object(notification.params);
        if (params != null) {
          final event = McpUiToolEvent.tryFromJson(params);
          if (event != null) {
            _mcpUiToolEvents.add(event);
          }
        }
        return;
      case kAcpHostPromptMethod:
        final params = AcpJson.object(notification.params);
        final prompt = params == null
            ? null
            : AcpHostPrompt.tryFromJson(params);
        if (prompt != null) _hostPrompts.add(prompt);
        return;
      case kAcpPeerPromptMethod:
        final params = AcpJson.object(notification.params);
        final prompt = params == null
            ? null
            : AcpPeerPrompt.tryFromJson(params);
        if (prompt != null) _peerPrompts.add(prompt);
        return;
      case kAcpPeerPromptWithdrawnMethod:
        final params = AcpJson.object(notification.params);
        final withdrawn = params == null
            ? null
            : AcpPeerPromptWithdrawn.tryFromJson(params);
        if (withdrawn != null) _peerPromptWithdrawals.add(withdrawn);
        return;
      case kAcpQueueMethod:
        final params = AcpJson.object(notification.params);
        final told = params == null ? null : AcpSharedQueue.tryFromJson(params);
        if (told == null) return;
        // A prompt comes with its content once. Later it is named alone.
        final known = {
          for (final prompt
              in _latestSharedQueues[told.sessionId]?.prompts ??
                  const <AcpSharedQueuedPrompt>[])
            if (prompt.content != null) (prompt.id, prompt.revision): prompt,
        };
        final queue = AcpSharedQueue(
          sessionId: told.sessionId,
          prompts: [
            for (final prompt in told.prompts)
              if (prompt.content == null &&
                  known[(prompt.id, prompt.revision)]?.content != null)
                prompt.withContent(
                  known[(prompt.id, prompt.revision)]!.content!,
                )
              else
                prompt,
          ],
        );
        _latestSharedQueues.remove(queue.sessionId);
        while (_latestSharedQueues.length >= _maxLatestSharedQueues) {
          _latestSharedQueues.remove(_latestSharedQueues.keys.first);
        }
        _latestSharedQueues[queue.sessionId] = queue;
        _sharedQueues.add(queue);
        return;
      case kAcpQueueReplyMethod:
        final params = AcpJson.object(notification.params);
        final reply = params == null ? null : AcpQueueReply.tryFromJson(params);
        if (reply != null) _queueReplies.add(reply);
        return;
      case kAcpQueueDoneMethod:
        final params = AcpJson.object(notification.params);
        final done = params == null ? null : AcpQueueDone.tryFromJson(params);
        if (done != null) _queueDone.add(done);
        return;
      case kAcpPeerRequestResolvedMethod:
        final requestId = AcpJson.object(notification.params)?['requestId'];
        if (requestId is String || requestId is int) {
          // The bridge has the request's answer from another device, or
          // gave the request to one, so this client sends none. Whatever
          // waited on it here is dropped like a cancelled request.
          connection.withdrawInboundRequest(requestId!);
          _emitRouterEvent(_RequestCancelled(requestId));
        }
        return;
      case kAcpBackgroundWorkSnapshotMethod:
        final params = AcpJson.object(notification.params);
        final snapshot = params == null
            ? null
            : AcpBackgroundWorkSnapshot.tryFromJson(params);
        if (snapshot != null) {
          _latestBackgroundWorkSnapshot = snapshot;
          _backgroundWorkSnapshots.add(snapshot);
        }
        return;
      case kAcpBridgeSessionSetupMethod:
        final params = AcpJson.object(notification.params);
        if (params != null) {
          final setup = AcpSessionSetupResult.fromJson(
            params,
            isReplay: notification.isReplay,
          );
          final sessionId = setup.sessionId;
          if (sessionId != null && sessionId.isNotEmpty) {
            _latestSessionSetups
              ..remove(sessionId)
              ..[sessionId] = setup;
            while (_latestSessionSetups.length > _maxRetainedSessionSetups) {
              _latestSessionSetups.remove(_latestSessionSetups.keys.first);
            }
            _sessionSetups.add(setup);
          }
        }
        return;
      case 'session/update':
        break;
      default:
        _extensionNotifications.add(
          AcpExtensionNotification(
            method: notification.method,
            params: notification.params,
            raw: notification.raw,
            isReplay: notification.isReplay,
          ),
        );
        return;
    }
    final params = AcpJson.object(notification.params);
    if (params == null) {
      return;
    }
    _updates.add(
      AcpSessionNotification.fromJson(params, isReplay: notification.isReplay),
    );
  }

  void _emitServerRequest(AcpJsonRpcServerRequest request) => _emitRouterEvent(
    _ServerRequestReceived(request, ++_receivedRequestCount),
  );

  void _emitRouterEvent(_RouterEvent event) {
    if (_closed) return;
    if (event case _RequestCancelled(:final requestId)) {
      _pendingRouterEvents.removeWhere((queued) {
        if (queued is! _ServerRequestReceived ||
            queued.request.id != requestId) {
          return false;
        }
        _queuedRouterBytes -= queued.retainedBytes;
        return true;
      });
    }
    if (_serverRequests.hasListener &&
        !_pendingServerRequestFlushScheduled &&
        !_mustWaitForRoots(event)) {
      _deliverRouterEvent(event);
      return;
    }
    if (_pendingRouterEvents.length >= _maxQueuedRouterEvents ||
        _queuedRouterBytes + event.retainedBytes > _maxQueuedRouterBytes) {
      if (event case _ServerRequestReceived(:final request)) {
        request
            .respondError(-32000, 'Too many buffered capability requests')
            .ignore();
      } else {
        // Losing a cancellation or completion could revive a stale decision.
        unawaited(close());
      }
      return;
    }
    _pendingRouterEvents.addLast(event);
    _queuedRouterBytes += event.retainedBytes;
  }

  bool _mustWaitForRoots(_RouterEvent event) =>
      _routingHeldForSetup &&
      event is _ServerRequestReceived &&
      switch (event.request.method) {
        'fs/read_text_file' ||
        'fs/write_text_file' ||
        'terminal/create' ||
        'session/request_permission' => true,
        _ => false,
      };

  void _deliverRouterEvent(_RouterEvent event) {
    switch (event) {
      case _ServerRequestReceived(:final request):
        // The agent may have withdrawn a queued request before any router
        // saw it; the connection already answered it, so never surface it.
        if (!request.isAnswered) _serverRequests.add(request);
      case _RequestCancelled(:final requestId):
        _serverRequestCancellations.add(requestId);
      case _ElicitationCompleted(:final elicitationId):
        _elicitationCompletions.add(elicitationId);
    }
  }

  void _schedulePendingServerRequestFlush() {
    if (_pendingServerRequestFlushScheduled || _closed) return;
    _pendingServerRequestFlushScheduled = true;
    scheduleMicrotask(_flushPendingServerRequests);
  }

  void _flushPendingServerRequests() {
    _pendingServerRequestFlushScheduled = false;
    if (_closed || !_serverRequests.hasListener) return;
    final count = _pendingRouterEvents.length;
    for (var i = 0; i < count && _pendingRouterEvents.isNotEmpty; i++) {
      final event = _pendingRouterEvents.removeFirst();
      if (_mustWaitForRoots(event)) {
        _pendingRouterEvents.addLast(event);
      } else {
        _queuedRouterBytes -= event.retainedBytes;
        _deliverRouterEvent(event);
      }
    }
  }

  void _requireCapability(String capability, bool supported) {
    if (!supported) throw AcpUnsupportedCapabilityException(capability);
  }
}

AcpJsonMap _requireObject(Object? value) {
  final object = AcpJson.object(value);
  if (object == null) {
    throw const AcpProtocolException('ACP response result must be an object');
  }
  return object;
}

/// A server request or a lifecycle notification about one, as delivered to
/// the capability router.
sealed class _RouterEvent {
  const _RouterEvent();

  int get retainedBytes => switch (this) {
    _ServerRequestReceived(:final request) => request.byteLength,
    _RequestCancelled(:final requestId) =>
      requestId is String ? 4 * requestId.length : 8,
    _ElicitationCompleted(:final elicitationId) => 4 * elicitationId.length,
  };
}

final class _ServerRequestReceived extends _RouterEvent {
  const _ServerRequestReceived(this.request, this.sequence);

  final int sequence;

  final AcpJsonRpcServerRequest request;
}

final class _RequestCancelled extends _RouterEvent {
  const _RequestCancelled(this.requestId);

  final AcpRequestId requestId;
}

final class _ElicitationCompleted extends _RouterEvent {
  const _ElicitationCompleted(this.elicitationId);

  final String elicitationId;
}
