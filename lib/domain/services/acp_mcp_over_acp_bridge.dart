import 'dart:async';

import 'package:uuid/uuid.dart';

import '../models/acp_json.dart';
import 'acp_json_rpc_connection.dart';

/// Standard JSON-RPC method name for MCP-over-ACP message envelopes.
const String kAcpMcpMessageMethod = 'mcp/message';

/// Legacy stateful MCP-over-ACP connect method (`v2.0.0-alpha.3` / t3code).
const String kAcpMcpConnectMethod = 'mcp/connect';

/// Legacy stateful MCP-over-ACP disconnect method (`v2.0.0-alpha.3` / t3code).
const String kAcpMcpDisconnectMethod = 'mcp/disconnect';

/// JSON-RPC invalid-params error code (`-32602`).
const int kAcpMcpInvalidParamsErrorCode = -32602;

/// JSON-RPC method-not-found error code (`-32601`).
const int kAcpMcpMethodNotFoundErrorCode = -32601;

/// JSON-RPC internal-error code (`-32603`).
const int kAcpMcpInternalErrorCode = -32603;

/// ACP MCP-over-ACP resource-limit error code (`-33000`).
const int kAcpMcpResourceLimitErrorCode = -33000;

/// ACP MCP-over-ACP server-registration-unavailable error code (`-33001`).
const int kAcpMcpServerUnavailableErrorCode = -33001;

/// ACP MCP-over-ACP backend/transport failure error code (`-33002`).
const int kAcpMcpBackendErrorCode = -33002;

/// Callback used to emit outbound client->agent `mcp/message` notifications.
typedef AcpMcpNotificationSender = Future<void> Function(AcpJsonMap params);

/// Callback invoked by an [AcpMcpServerHandler] to send a correlated outbound
/// MCP notification back to the agent.
typedef AcpMcpRequestNotificationEmitter = Future<void> Function(
  String method, {
  AcpJsonMap? params,
  AcpJsonMap meta,
});

/// An inner MCP JSON-RPC error returned inside Revision 1's `{ "error": ... }`
/// outcome carrier (still an outer JSON-RPC result) or mapped to an outer
/// JSON-RPC error in Revision 2.
final class AcpMcpRpcError {
  /// Creates an inner MCP JSON-RPC error.
  const AcpMcpRpcError({required this.code, required this.message, this.data});

  /// Inner MCP JSON-RPC error code.
  final int code;

  /// Human-readable error message.
  final String message;

  /// Optional structured error data.
  final Object? data;

  /// Encodes this error to the ACP `McpError` wire object.
  AcpJsonMap toJson() => <String, Object?>{
    'code': code,
    'message': message,
    if (data != null) 'data': data,
  };
}

/// Outcome of handling one inner MCP request inside [AcpMcpOverAcpBridge].
sealed class AcpMcpMessageOutcome {
  const AcpMcpMessageOutcome();
}

/// Successful inner MCP response carrying [result] (which may be `null`).
final class AcpMcpMessageResult extends AcpMcpMessageOutcome {
  /// Creates a successful inner MCP outcome.
  const AcpMcpMessageResult(
    this.result, {
    this.meta = const <String, Object?>{},
  });

  /// Inner MCP JSON result value (any JSON value, including `null`).
  final Object? result;

  /// Optional outer ACP `_meta`.
  final AcpJsonMap meta;
}

/// Inner MCP protocol/tool error outcome.
///
/// In Revision 1 (stateless `serverId` + `requestId`), this is serialized as an
/// outer JSON-RPC `result` containing `{ "error": ... }` to preserve
/// error-domain provenance. In Revision 2 (stateful `connectionId`), it is
/// returned as an outer JSON-RPC error.
final class AcpMcpMessageError extends AcpMcpMessageOutcome {
  /// Creates an inner MCP error outcome.
  const AcpMcpMessageError(this.error, {this.meta = const <String, Object?>{}});

  /// Inner MCP error details.
  final AcpMcpRpcError error;

  /// Optional outer ACP `_meta`.
  final AcpJsonMap meta;
}

/// Outer ACP JSON-RPC binding failure (returned as an outer JSON-RPC `error`).
final class AcpMcpOuterRpcException implements Exception {
  /// Creates an outer JSON-RPC binding error.
  const AcpMcpOuterRpcException(this.code, this.message, {this.data});

  /// Outer JSON-RPC error code (for example `-32602`, `-33001`, `-33002`).
  final int code;

  /// Error message safe to return to the agent.
  final String message;

  /// Optional structured error data.
  final Object? data;

  @override
  String toString() => 'AcpMcpOuterRpcException($code: $message)';
}

/// Cooperative cancellation token delivered to an [AcpMcpServerHandler] on an
/// [AcpMcpIncomingRequest].
///
/// Signals peer `$/cancel_request`, server unregistration/replacement,
/// connection teardown, or bridge disposal.
final class AcpMcpRequestCancellation {
  final Completer<void> _completer = Completer<void>();
  final List<void Function()> _listeners = <void Function()>[];
  var _cancelled = false;

  /// Whether this MCP operation has been cancelled.
  bool get isCancelled => _cancelled;

  /// Completes once when this MCP operation is cancelled. Never errors.
  Future<void> get cancelled => _completer.future;

  /// Registers [listener] to run when cancelled (or immediately if already
  /// cancelled).
  void onCancel(void Function() listener) {
    if (_cancelled) {
      listener();
      return;
    }
    _listeners.add(listener);
  }

  void _cancel() {
    if (_cancelled) return;
    _cancelled = true;
    if (!_completer.isCompleted) _completer.complete();
    final listeners = List<void Function()>.of(_listeners);
    _listeners.clear();
    for (final listener in listeners) {
      try {
        listener();
      } on Object {
        // Best-effort cancellation callback.
      }
    }
  }
}

/// One incoming MCP-over-ACP request routed to a registered server handler.
final class AcpMcpIncomingRequest {
  /// Creates an incoming MCP request.
  const AcpMcpIncomingRequest({
    required this.serverId,
    required this.method,
    this.params,
    this.requestId,
    this.connectionId,
    this.sessionId,
    this.toolCallId,
    this.meta = const <String, Object?>{},
    this.sendNotification,
    this.cancellation,
  });

  /// Registered target MCP server identifier.
  final String serverId;

  /// Inner MCP JSON-RPC method (for example `tools/list` or `tools/call`).
  final String method;

  /// Optional inner MCP request parameters.
  final AcpJsonMap? params;

  /// Logical inner MCP request identifier (present for Revision 1 stateless).
  final String? requestId;

  /// Stateful connection identifier (present for Revision 2 legacy).
  final String? connectionId;

  /// Optional ACP session identifier associated with this request (Revision 1).
  final String? sessionId;

  /// Optional ACP tool-call identifier associated with this request
  /// (Revision 1; guaranteed non-null only when [sessionId] is also non-null).
  final String? toolCallId;

  /// Outer ACP `_meta` carried on the `mcp/message` envelope.
  final AcpJsonMap meta;

  /// Emits an outbound MCP notification correlated with this request.
  ///
  /// Bound to this individual operation's lifetime: becomes a no-op once the
  /// request completes, is cancelled, or its registration/connection ends.
  final AcpMcpRequestNotificationEmitter? sendNotification;

  /// Cooperative cancellation handle for this individual request.
  final AcpMcpRequestCancellation? cancellation;

  /// Whether this request arrived over Revision 1 (stateless) framing.
  bool get isStateless => requestId != null;
}

/// One incoming MCP-over-ACP notification routed to a registered server handler.
final class AcpMcpIncomingNotification {
  /// Creates an incoming MCP notification.
  const AcpMcpIncomingNotification({
    required this.serverId,
    required this.method,
    this.params,
    this.requestId,
    this.connectionId,
    this.meta = const <String, Object?>{},
  });

  /// Registered target MCP server identifier.
  final String serverId;

  /// Inner MCP notification method.
  final String method;

  /// Optional inner MCP notification parameters.
  final AcpJsonMap? params;

  /// Optional Revision 1 request identifier.
  final String? requestId;

  /// Optional Revision 2 connection identifier.
  final String? connectionId;

  /// Outer ACP `_meta`.
  final AcpJsonMap meta;
}

/// Handler implemented by client-hosted MCP-over-ACP servers.
abstract class AcpMcpServerHandler {
  /// Creates a handler.
  const AcpMcpServerHandler();

  /// Handles an inner MCP request and returns an outcome carrier.
  Future<AcpMcpMessageOutcome> handleRequest(AcpMcpIncomingRequest request);

  /// Handles an inbound MCP notification (defaults to a no-op).
  Future<void> handleNotification(
    AcpMcpIncomingNotification notification,
  ) async {}

  /// Called when a Revision 2 `mcp/connect` establishes [connectionId].
  Future<void> onConnect(String connectionId) async {}

  /// Called when a Revision 2 `mcp/disconnect` closes [connectionId] or the
  /// server is unregistered.
  Future<void> onDisconnect(String connectionId) async {}
}

/// Callback-based [AcpMcpServerHandler] for concise registrations and tests.
final class AcpMcpFunctionServerHandler extends AcpMcpServerHandler {
  /// Creates a callback-backed MCP server handler.
  const AcpMcpFunctionServerHandler({
    required Future<AcpMcpMessageOutcome> Function(AcpMcpIncomingRequest)
    onRequest,
    Future<void> Function(AcpMcpIncomingNotification)? onNotification,
    Future<void> Function(String connectionId)? onConnect,
    Future<void> Function(String connectionId)? onDisconnect,
  }) : _onRequest = onRequest,
       _onNotification = onNotification,
       _onConnect = onConnect,
       _onDisconnect = onDisconnect;

  final Future<AcpMcpMessageOutcome> Function(AcpMcpIncomingRequest) _onRequest;
  final Future<void> Function(AcpMcpIncomingNotification)? _onNotification;
  final Future<void> Function(String connectionId)? _onConnect;
  final Future<void> Function(String connectionId)? _onDisconnect;

  @override
  Future<AcpMcpMessageOutcome> handleRequest(AcpMcpIncomingRequest request) =>
      _onRequest(request);

  @override
  Future<void> handleNotification(
    AcpMcpIncomingNotification notification,
  ) async {
    await _onNotification?.call(notification);
  }

  @override
  Future<void> onConnect(String connectionId) async {
    await _onConnect?.call(connectionId);
  }

  @override
  Future<void> onDisconnect(String connectionId) async {
    await _onDisconnect?.call(connectionId);
  }
}

final class _RegisteredMcpServer {
  _RegisteredMcpServer({
    required this.registrationId,
    required this.serverId,
    required this.handler,
  });

  final int registrationId;
  final String serverId;
  final AcpMcpServerHandler handler;
  bool active = true;
}

final class _StatefulMcpConnection {
  _StatefulMcpConnection({
    required this.connectionId,
    required this.registration,
  });

  final String connectionId;
  final _RegisteredMcpServer registration;
  final Set<AcpMcpRequestCancellation> inFlightCancellations =
      <AcpMcpRequestCancellation>{};
  bool active = true;

  void deactivate() {
    if (!active) return;
    active = false;
    final pending = inFlightCancellations.toList(growable: false);
    inFlightCancellations.clear();
    for (final token in pending) {
      token._cancel();
    }
  }
}

final class _ActiveStatelessOperation {
  _ActiveStatelessOperation({
    required this.key,
    required this.registration,
    required this.onRelease,
  });

  final (String, String) key;
  final _RegisteredMcpServer registration;
  final void Function(_ActiveStatelessOperation operation) onRelease;
  final AcpMcpRequestCancellation cancellation = AcpMcpRequestCancellation();
  bool active = true;
  int? cancelErrorCode;
  String? cancelErrorMessage;

  void complete() {
    if (!active) return;
    active = false;
    onRelease(this);
  }

  void cancel({required int errorCode, required String errorMessage}) {
    if (!active) return;
    active = false;
    cancelErrorCode = errorCode;
    cancelErrorMessage = errorMessage;
    onRelease(this);
    cancellation._cancel();
  }
}

/// Dual-revision MCP-over-ACP bridge supporting both:
///
/// 1. **Revision 1 (upstream `v1.35.0` / `v2.0.0-beta.4` stateless)**:
///    `mcp/message` keyed by `serverId` + `requestId`, returning the
///    `{ "result": ... }` / `{ "error": ... }` outcome carrier and supporting
///    outbound client->agent `mcp/message` notifications.
/// 2. **Revision 2 (legacy stateful `v2.0.0-alpha.3` / t3code)**:
///    `mcp/connect` (`{ serverId }` -> `{ connectionId }`), `mcp/disconnect`
///    (`{ connectionId }` -> `{}`), and bidirectional `mcp/message` keyed by
///    `connectionId` returning the raw inner MCP result directly.
///
/// Incoming `mcp/message` envelopes dispatch unambiguously on `"serverId"` vs
/// `"connectionId"`.
final class AcpMcpOverAcpBridge {
  /// Creates a bridge with an optional outbound notification sender.
  AcpMcpOverAcpBridge({
    AcpMcpNotificationSender? sendNotification,
    String Function()? connectionIdFactory,
    this.maxConnections = 128,
    this.maxActiveRequests = 256,
  }) : _sendNotification = sendNotification,
       _connectionIdFactory = connectionIdFactory ?? const Uuid().v4;

  /// Maximum concurrent Revision 2 stateful connections.
  final int maxConnections;

  /// Maximum concurrent Revision 1 in-flight `(serverId, requestId)` calls.
  final int maxActiveRequests;

  final AcpMcpNotificationSender? _sendNotification;
  final String Function() _connectionIdFactory;
  final Map<String, _RegisteredMcpServer> _servers =
      <String, _RegisteredMcpServer>{};
  final Map<String, _StatefulMcpConnection> _connections =
      <String, _StatefulMcpConnection>{};
  final Map<(String, String), _ActiveStatelessOperation>
  _activeStatelessRequests = <(String, String), _ActiveStatelessOperation>{};
  var _nextRegistrationId = 0;

  /// Whether [method] is an MCP-over-ACP RPC method handled by this bridge.
  static bool isMcpMethod(String method) =>
      method == kAcpMcpMessageMethod ||
      method == kAcpMcpConnectMethod ||
      method == kAcpMcpDisconnectMethod;

  /// Currently registered server identifiers.
  Set<String> get registeredServerIds =>
      Set<String>.unmodifiable(_servers.keys);

  /// Active Revision 2 connection identifiers.
  Set<String> get activeConnectionIds =>
      Set<String>.unmodifiable(_connections.keys);

  /// Whether [serverId] is currently registered.
  bool hasServer(String serverId) => _servers.containsKey(serverId);

  /// Registers [handler] under [serverId].
  ///
  /// Each registration receives a unique internal token. Replacing an existing
  /// registration cleanly isolates and disconnects the prior handler's
  /// stateful connections and cancels its in-flight stateless operations so
  /// existing connections are never redirected to a handler that did not
  /// receive `onConnect`.
  void registerServer(String serverId, AcpMcpServerHandler handler) {
    final trimmed = serverId.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError.value(serverId, 'serverId', 'Must be non-empty');
    }
    final previous = _servers[trimmed];
    if (previous != null) {
      _teardownRegistration(previous);
    }
    _servers[trimmed] = _RegisteredMcpServer(
      registrationId: ++_nextRegistrationId,
      serverId: trimmed,
      handler: handler,
    );
  }

  /// Unregisters [serverId], cancels its in-flight stateless operations, and
  /// tears down any Revision 2 connections bound to it.
  void unregisterServer(String serverId) {
    final removed = _servers.remove(serverId);
    if (removed != null) {
      _teardownRegistration(removed);
    }
  }

  void _teardownRegistration(_RegisteredMcpServer registration) {
    registration.active = false;
    final activeOps = _activeStatelessRequests.values
        .where((op) => identical(op.registration, registration))
        .toList(growable: false);
    for (final op in activeOps) {
      op.cancel(
        errorCode: kAcpMcpServerUnavailableErrorCode,
        errorMessage: 'MCP server is not available',
      );
    }
    final droppedConnections = _connections.values
        .where((conn) => identical(conn.registration, registration))
        .toList(growable: false);
    for (final conn in droppedConnections) {
      _connections.remove(conn.connectionId);
      conn.deactivate();
      unawaited(_disconnectSafely(registration.handler, conn.connectionId));
    }
  }

  /// Handles an incoming agent->client JSON-RPC request (`mcp/message`,
  /// `mcp/connect`, or `mcp/disconnect`) and returns the JSON result value, or
  /// throws [AcpMcpOuterRpcException] for outer ACP binding failures.
  ///
  /// When [cancelSignal] completes while an operation is in flight, the bridge
  /// immediately cancels the operation's [AcpMcpRequestCancellation], releases
  /// its active slot, and silences its per-operation notification emitter.
  Future<Object?> handleRequest(
    String method,
    Object? params, {
    Future<void>? cancelSignal,
  }) => switch (method) {
    kAcpMcpMessageMethod => _handleMessageRequest(
      params,
      cancelSignal: cancelSignal,
    ),
    kAcpMcpConnectMethod => _handleConnect(params),
    kAcpMcpDisconnectMethod => _handleDisconnect(params),
    _ => throw const AcpMcpOuterRpcException(
      kAcpMcpMethodNotFoundErrorCode,
      'Unknown MCP-over-ACP method',
    ),
  };

  /// Convenience adapter that routes an [AcpJsonRpcServerRequest] through
  /// [handleRequest] and writes the JSON-RPC response or error.
  Future<void> handleServerRequest(AcpJsonRpcServerRequest request) async {
    if (request.isCancelled) return;
    try {
      final result = await handleRequest(
        request.method,
        request.params,
        cancelSignal: request.cancelled,
      );
      if (!request.isAnswered) {
        await request.respond(result);
      }
    } on AcpMcpOuterRpcException catch (error) {
      if (!request.isAnswered) {
        await request.respondError(error.code, error.message, data: error.data);
      }
    } on Object {
      if (!request.isAnswered) {
        await request.respondError(
          kAcpMcpBackendErrorCode,
          'MCP backend failure',
        );
      }
    }
  }

  /// Handles an inbound agent->client `mcp/message` notification (for example
  /// Revision 2 bidirectional notifications keyed by `connectionId`).
  Future<void> handleNotification(String method, Object? params) async {
    if (method != kAcpMcpMessageMethod) return;
    final map = AcpJson.object(params);
    if (map == null) return;
    final innerMethod = AcpJson.string(map, 'method');
    if (innerMethod == null || innerMethod.isEmpty) return;
    final rawInnerParams = map['params'];
    if (rawInnerParams != null && rawInnerParams is! Map) return;
    final innerParams = rawInnerParams == null
        ? null
        : AcpJson.object(rawInnerParams);
    final meta = AcpJson.meta(map);

    final hasServerId = map.containsKey('serverId');
    final hasConnectionId = map.containsKey('connectionId');
    if (hasServerId == hasConnectionId) return;

    if (hasConnectionId) {
      final connectionId = AcpJson.identifier(map, 'connectionId');
      if (connectionId == null || connectionId.isEmpty) return;
      final connection = _connections[connectionId];
      if (connection == null ||
          !connection.active ||
          !connection.registration.active) {
        return;
      }
      await connection.registration.handler.handleNotification(
        AcpMcpIncomingNotification(
          serverId: connection.registration.serverId,
          method: innerMethod,
          params: innerParams,
          connectionId: connectionId,
          meta: meta,
        ),
      );
      return;
    }

    final serverId = AcpJson.identifier(map, 'serverId');
    final requestId = AcpJson.identifier(map, 'requestId');
    if (serverId == null || serverId.isEmpty) return;
    final registration = _servers[serverId];
    if (registration == null || !registration.active) return;
    await registration.handler.handleNotification(
      AcpMcpIncomingNotification(
        serverId: serverId,
        method: innerMethod,
        params: innerParams,
        requestId: requestId,
        meta: meta,
      ),
    );
  }

  /// Sends a Revision 1 outbound client->agent `mcp/message` notification
  /// correlated with an active `(serverId, requestId)` call.
  Future<void> sendNotificationForRequest({
    required String serverId,
    required String requestId,
    required String method,
    AcpJsonMap? params,
    AcpJsonMap meta = const <String, Object?>{},
  }) async {
    final sender = _sendNotification;
    if (sender == null) return;
    await sender(<String, Object?>{
      'serverId': serverId,
      'requestId': requestId,
      'method': method,
      'params': ?params,
      if (meta.isNotEmpty) '_meta': meta,
    });
  }

  /// Sends a Revision 2 outbound client->agent `mcp/message` notification
  /// over an open [connectionId].
  Future<void> sendNotificationForConnection({
    required String connectionId,
    required String method,
    AcpJsonMap? params,
    AcpJsonMap meta = const <String, Object?>{},
  }) async {
    final sender = _sendNotification;
    if (sender == null) return;
    await sender(<String, Object?>{
      'connectionId': connectionId,
      'method': method,
      'params': ?params,
      if (meta.isNotEmpty) '_meta': meta,
    });
  }

  /// Clears all active connections, in-flight requests, and server
  /// registrations.
  Future<void> dispose() async {
    final activeOps = _activeStatelessRequests.values.toList(growable: false);
    _activeStatelessRequests.clear();
    for (final op in activeOps) {
      op.cancel(
        errorCode: kAcpMcpServerUnavailableErrorCode,
        errorMessage: 'MCP server is not available',
      );
    }
    final connections = _connections.values.toList(growable: false);
    _connections.clear();
    for (final registration in _servers.values) {
      registration.active = false;
    }
    _servers.clear();
    for (final connection in connections) {
      connection.deactivate();
      await _disconnectSafely(
        connection.registration.handler,
        connection.connectionId,
      );
    }
  }

  Future<AcpJsonMap> _handleConnect(Object? rawParams) async {
    final map = AcpJson.object(rawParams);
    if (map == null) {
      throw const AcpMcpOuterRpcException(
        kAcpMcpInvalidParamsErrorCode,
        'mcp/connect params must be an object',
      );
    }
    final serverId = AcpJson.identifier(map, 'serverId');
    if (serverId == null || serverId.isEmpty) {
      throw const AcpMcpOuterRpcException(
        kAcpMcpInvalidParamsErrorCode,
        'mcp/connect requires a non-empty serverId',
      );
    }
    final registration = _servers[serverId];
    if (registration == null || !registration.active) {
      throw const AcpMcpOuterRpcException(
        kAcpMcpServerUnavailableErrorCode,
        'MCP server is not available',
      );
    }
    if (_connections.length >= maxConnections) {
      throw const AcpMcpOuterRpcException(
        kAcpMcpResourceLimitErrorCode,
        'Too many active MCP connections',
      );
    }
    final connectionId = _connectionIdFactory();
    final connection = _StatefulMcpConnection(
      connectionId: connectionId,
      registration: registration,
    );
    _connections[connectionId] = connection;
    try {
      await registration.handler.onConnect(connectionId);
    } on AcpMcpOuterRpcException {
      if (identical(_connections[connectionId], connection)) {
        _connections.remove(connectionId);
      }
      connection.deactivate();
      rethrow;
    } on Object {
      if (identical(_connections[connectionId], connection)) {
        _connections.remove(connectionId);
      }
      connection.deactivate();
      throw const AcpMcpOuterRpcException(
        kAcpMcpBackendErrorCode,
        'MCP server failed to connect',
      );
    }
    if (!registration.active ||
        !connection.active ||
        !identical(_connections[connectionId], connection)) {
      if (identical(_connections[connectionId], connection)) {
        _connections.remove(connectionId);
      }
      connection.deactivate();
      throw const AcpMcpOuterRpcException(
        kAcpMcpServerUnavailableErrorCode,
        'MCP server is not available',
      );
    }
    return <String, Object?>{'connectionId': connectionId};
  }

  Future<AcpJsonMap> _handleDisconnect(Object? rawParams) async {
    final map = AcpJson.object(rawParams);
    if (map == null) {
      throw const AcpMcpOuterRpcException(
        kAcpMcpInvalidParamsErrorCode,
        'mcp/disconnect params must be an object',
      );
    }
    final connectionId = AcpJson.identifier(map, 'connectionId');
    if (connectionId == null || connectionId.isEmpty) {
      throw const AcpMcpOuterRpcException(
        kAcpMcpInvalidParamsErrorCode,
        'mcp/disconnect requires a non-empty connectionId',
      );
    }
    final connection = _connections.remove(connectionId);
    if (connection == null) {
      throw const AcpMcpOuterRpcException(
        kAcpMcpInvalidParamsErrorCode,
        'Unknown MCP connectionId',
      );
    }
    connection.deactivate();
    await _disconnectSafely(connection.registration.handler, connectionId);
    return const <String, Object?>{};
  }

  Future<Object?> _handleMessageRequest(
    Object? rawParams, {
    Future<void>? cancelSignal,
  }) async {
    final map = AcpJson.object(rawParams);
    if (map == null) {
      throw const AcpMcpOuterRpcException(
        kAcpMcpInvalidParamsErrorCode,
        'mcp/message params must be an object',
      );
    }
    final hasServerId = map.containsKey('serverId');
    final hasConnectionId = map.containsKey('connectionId');
    if (hasServerId == hasConnectionId) {
      throw const AcpMcpOuterRpcException(
        kAcpMcpInvalidParamsErrorCode,
        'mcp/message requires either serverId or connectionId',
      );
    }
    final innerMethod = AcpJson.string(map, 'method');
    if (innerMethod == null || innerMethod.isEmpty) {
      throw const AcpMcpOuterRpcException(
        kAcpMcpInvalidParamsErrorCode,
        'mcp/message requires a non-empty method',
      );
    }
    final rawInnerParams = map['params'];
    if (rawInnerParams != null && rawInnerParams is! Map) {
      throw const AcpMcpOuterRpcException(
        kAcpMcpInvalidParamsErrorCode,
        'mcp/message inner params must be an object or null',
      );
    }
    final innerParams = rawInnerParams == null
        ? null
        : AcpJson.object(rawInnerParams);
    final meta = AcpJson.meta(map);

    if (hasServerId) {
      return _handleStatelessMessage(
        map: map,
        innerMethod: innerMethod,
        innerParams: innerParams,
        meta: meta,
        cancelSignal: cancelSignal,
      );
    }
    return _handleStatefulMessage(
      map: map,
      innerMethod: innerMethod,
      innerParams: innerParams,
      meta: meta,
      cancelSignal: cancelSignal,
    );
  }

  void _releaseStatelessOperation(_ActiveStatelessOperation operation) {
    if (identical(_activeStatelessRequests[operation.key], operation)) {
      _activeStatelessRequests.remove(operation.key);
    }
  }

  Future<AcpJsonMap> _handleStatelessMessage({
    required AcpJsonMap map,
    required String innerMethod,
    required AcpJsonMap? innerParams,
    required AcpJsonMap meta,
    Future<void>? cancelSignal,
  }) async {
    final serverId = AcpJson.identifier(map, 'serverId');
    final requestId = AcpJson.identifier(map, 'requestId');
    if (serverId == null ||
        serverId.isEmpty ||
        requestId == null ||
        requestId.isEmpty) {
      throw const AcpMcpOuterRpcException(
        kAcpMcpInvalidParamsErrorCode,
        'Stateless mcp/message requires non-empty serverId and requestId',
      );
    }

    String? sessionId;
    if (map['sessionId'] != null) {
      sessionId = AcpJson.identifier(map, 'sessionId');
      if (sessionId == null || sessionId.isEmpty) {
        throw const AcpMcpOuterRpcException(
          kAcpMcpInvalidParamsErrorCode,
          'Invalid sessionId on mcp/message',
        );
      }
    }
    String? toolCallId;
    if (map['toolCallId'] != null) {
      toolCallId = AcpJson.identifier(map, 'toolCallId');
      if (toolCallId == null || toolCallId.isEmpty) {
        throw const AcpMcpOuterRpcException(
          kAcpMcpInvalidParamsErrorCode,
          'Invalid toolCallId on mcp/message',
        );
      }
      if (sessionId == null) {
        throw const AcpMcpOuterRpcException(
          kAcpMcpInvalidParamsErrorCode,
          'toolCallId requires sessionId on mcp/message',
        );
      }
    }

    final registration = _servers[serverId];
    if (registration == null || !registration.active) {
      throw const AcpMcpOuterRpcException(
        kAcpMcpServerUnavailableErrorCode,
        'MCP server is not available',
      );
    }

    final activeKey = (serverId, requestId);
    if (_activeStatelessRequests.containsKey(activeKey)) {
      throw const AcpMcpOuterRpcException(
        kAcpMcpInvalidParamsErrorCode,
        'Duplicate active (serverId, requestId) on mcp/message',
      );
    }
    if (_activeStatelessRequests.length >= maxActiveRequests) {
      throw const AcpMcpOuterRpcException(
        kAcpMcpResourceLimitErrorCode,
        'Too many active MCP requests',
      );
    }

    final operation = _ActiveStatelessOperation(
      key: activeKey,
      registration: registration,
      onRelease: _releaseStatelessOperation,
    );
    _activeStatelessRequests[activeKey] = operation;

    if (cancelSignal != null) {
      unawaited(
        cancelSignal.then<void>(
          (_) => operation.cancel(
            errorCode: acpRequestCancelledErrorCode,
            errorMessage: 'Request cancelled',
          ),
          onError: (Object _, StackTrace _) {},
        ),
      );
    }

    final resultCompleter = Completer<AcpJsonMap>();
    operation.cancellation.onCancel(() {
      if (!resultCompleter.isCompleted) {
        resultCompleter.completeError(
          AcpMcpOuterRpcException(
            operation.cancelErrorCode ?? acpRequestCancelledErrorCode,
            operation.cancelErrorMessage ?? 'Request cancelled',
          ),
        );
      }
    });

    final Future<AcpMcpMessageOutcome> handlerFuture;
    try {
      handlerFuture = registration.handler.handleRequest(
        AcpMcpIncomingRequest(
          serverId: serverId,
          method: innerMethod,
          params: innerParams,
          requestId: requestId,
          sessionId: sessionId,
          toolCallId: toolCallId,
          meta: meta,
          cancellation: operation.cancellation,
          sendNotification:
              (notifMethod, {params, meta = const <String, Object?>{}}) async {
                if (!operation.active ||
                    operation.cancellation.isCancelled ||
                    !registration.active) {
                  return;
                }
                await sendNotificationForRequest(
                  serverId: serverId,
                  requestId: requestId,
                  method: notifMethod,
                  params: params,
                  meta: meta,
                );
              },
        ),
      );
    } on AcpMcpOuterRpcException catch (error) {
      operation.complete();
      if (!resultCompleter.isCompleted) {
        resultCompleter.completeError(error);
      }
      return resultCompleter.future;
    } on Object {
      operation.complete();
      if (!resultCompleter.isCompleted) {
        resultCompleter.completeError(
          const AcpMcpOuterRpcException(
            kAcpMcpBackendErrorCode,
            'MCP backend failure',
          ),
        );
      }
      return resultCompleter.future;
    }

    unawaited(
      handlerFuture.then<void>(
        (outcome) {
          final stillActive = operation.active;
          operation.complete();
          if (!stillActive || resultCompleter.isCompleted) return;
          resultCompleter.complete(switch (outcome) {
            AcpMcpMessageResult(:final result, :final meta) =>
              <String, Object?>{
                'result': result,
                if (meta.isNotEmpty) '_meta': meta,
              },
            AcpMcpMessageError(:final error, :final meta) => <String, Object?>{
              'error': error.toJson(),
              if (meta.isNotEmpty) '_meta': meta,
            },
          });
        },
        onError: (Object error, StackTrace _) {
          final stillActive = operation.active;
          operation.complete();
          if (!stillActive || resultCompleter.isCompleted) return;
          if (error is AcpMcpOuterRpcException) {
            resultCompleter.completeError(error);
          } else {
            resultCompleter.completeError(
              const AcpMcpOuterRpcException(
                kAcpMcpBackendErrorCode,
                'MCP backend failure',
              ),
            );
          }
        },
      ),
    );

    return resultCompleter.future;
  }

  Future<Object?> _handleStatefulMessage({
    required AcpJsonMap map,
    required String innerMethod,
    required AcpJsonMap? innerParams,
    required AcpJsonMap meta,
    Future<void>? cancelSignal,
  }) async {
    final connectionId = AcpJson.identifier(map, 'connectionId');
    if (connectionId == null || connectionId.isEmpty) {
      throw const AcpMcpOuterRpcException(
        kAcpMcpInvalidParamsErrorCode,
        'Stateful mcp/message requires a non-empty connectionId',
      );
    }
    final connection = _connections[connectionId];
    if (connection == null) {
      throw const AcpMcpOuterRpcException(
        kAcpMcpInvalidParamsErrorCode,
        'Unknown MCP connectionId',
      );
    }
    final registration = connection.registration;
    if (!connection.active || !registration.active) {
      throw const AcpMcpOuterRpcException(
        kAcpMcpServerUnavailableErrorCode,
        'MCP server is not available',
      );
    }

    final cancellation = AcpMcpRequestCancellation();
    connection.inFlightCancellations.add(cancellation);
    var operationActive = true;

    if (cancelSignal != null) {
      unawaited(
        cancelSignal.then<void>((_) {
          operationActive = false;
          connection.inFlightCancellations.remove(cancellation);
          cancellation._cancel();
        }, onError: (Object _, StackTrace _) {}),
      );
    }

    try {
      final outcome = await registration.handler.handleRequest(
        AcpMcpIncomingRequest(
          serverId: registration.serverId,
          method: innerMethod,
          params: innerParams,
          connectionId: connectionId,
          meta: meta,
          cancellation: cancellation,
          sendNotification:
              (notifMethod, {params, meta = const <String, Object?>{}}) async {
                if (!operationActive ||
                    cancellation.isCancelled ||
                    !connection.active ||
                    !registration.active) {
                  return;
                }
                await sendNotificationForConnection(
                  connectionId: connectionId,
                  method: notifMethod,
                  params: params,
                  meta: meta,
                );
              },
        ),
      );
      return switch (outcome) {
        AcpMcpMessageResult(:final result) => result,
        AcpMcpMessageError(:final error) => throw AcpMcpOuterRpcException(
          error.code,
          error.message,
          data: error.data,
        ),
      };
    } on AcpMcpOuterRpcException {
      rethrow;
    } on Object {
      throw const AcpMcpOuterRpcException(
        kAcpMcpInternalErrorCode,
        'MCP server error',
      );
    } finally {
      operationActive = false;
      connection.inFlightCancellations.remove(cancellation);
    }
  }

  Future<void> _disconnectSafely(
    AcpMcpServerHandler handler,
    String connectionId,
  ) async {
    try {
      await handler.onDisconnect(connectionId);
    } on Object {
      // Best-effort cleanup during disconnect/unregister.
    }
  }
}
