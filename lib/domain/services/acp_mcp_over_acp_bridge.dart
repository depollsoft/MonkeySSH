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
  final AcpMcpRequestNotificationEmitter? sendNotification;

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
  final Map<String, AcpMcpServerHandler> _servers =
      <String, AcpMcpServerHandler>{};
  final Map<String, String> _connectionToServer = <String, String>{};
  final Set<(String, String)> _activeStatelessRequests = <(String, String)>{};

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
      Set<String>.unmodifiable(_connectionToServer.keys);

  /// Whether [serverId] is currently registered.
  bool hasServer(String serverId) => _servers.containsKey(serverId);

  /// Registers [handler] under [serverId].
  void registerServer(String serverId, AcpMcpServerHandler handler) {
    final trimmed = serverId.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError.value(serverId, 'serverId', 'Must be non-empty');
    }
    _servers[trimmed] = handler;
  }

  /// Unregisters [serverId] and tears down any Revision 2 connections bound to
  /// it.
  void unregisterServer(String serverId) {
    final removed = _servers.remove(serverId);
    final droppedConnections = <String>[
      for (final MapEntry(:key, :value) in _connectionToServer.entries)
        if (value == serverId) key,
    ];
    for (final connectionId in droppedConnections) {
      _connectionToServer.remove(connectionId);
      if (removed != null) {
        unawaited(_disconnectSafely(removed, connectionId));
      }
    }
  }

  /// Handles an incoming agent->client JSON-RPC request (`mcp/message`,
  /// `mcp/connect`, or `mcp/disconnect`) and returns the JSON result value, or
  /// throws [AcpMcpOuterRpcException] for outer ACP binding failures.
  Future<Object?> handleRequest(String method, Object? params) =>
      switch (method) {
        kAcpMcpMessageMethod => _handleMessageRequest(params),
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
    try {
      final result = await handleRequest(request.method, request.params);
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
      final serverId = _connectionToServer[connectionId];
      if (serverId == null) return;
      final handler = _servers[serverId];
      if (handler == null) return;
      await handler.handleNotification(
        AcpMcpIncomingNotification(
          serverId: serverId,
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
    final handler = _servers[serverId];
    if (handler == null) return;
    await handler.handleNotification(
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

  /// Clears all active connections and server registrations.
  Future<void> dispose() async {
    final entries = _connectionToServer.entries.toList(growable: false);
    _connectionToServer.clear();
    for (final MapEntry(key: connectionId, value: serverId) in entries) {
      final handler = _servers[serverId];
      if (handler != null) {
        await _disconnectSafely(handler, connectionId);
      }
    }
    _servers.clear();
    _activeStatelessRequests.clear();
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
    final handler = _servers[serverId];
    if (handler == null) {
      throw const AcpMcpOuterRpcException(
        kAcpMcpServerUnavailableErrorCode,
        'MCP server is not available',
      );
    }
    if (_connectionToServer.length >= maxConnections) {
      throw const AcpMcpOuterRpcException(
        kAcpMcpResourceLimitErrorCode,
        'Too many active MCP connections',
      );
    }
    final connectionId = _connectionIdFactory();
    _connectionToServer[connectionId] = serverId;
    try {
      await handler.onConnect(connectionId);
    } on AcpMcpOuterRpcException {
      _connectionToServer.remove(connectionId);
      rethrow;
    } on Object {
      _connectionToServer.remove(connectionId);
      throw const AcpMcpOuterRpcException(
        kAcpMcpBackendErrorCode,
        'MCP server failed to connect',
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
    final serverId = _connectionToServer.remove(connectionId);
    if (serverId == null) {
      throw const AcpMcpOuterRpcException(
        kAcpMcpInvalidParamsErrorCode,
        'Unknown MCP connectionId',
      );
    }
    final handler = _servers[serverId];
    if (handler != null) {
      await _disconnectSafely(handler, connectionId);
    }
    return const <String, Object?>{};
  }

  Future<Object?> _handleMessageRequest(Object? rawParams) async {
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
      );
    }
    return _handleStatefulMessage(
      map: map,
      innerMethod: innerMethod,
      innerParams: innerParams,
      meta: meta,
    );
  }

  Future<AcpJsonMap> _handleStatelessMessage({
    required AcpJsonMap map,
    required String innerMethod,
    required AcpJsonMap? innerParams,
    required AcpJsonMap meta,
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

    final handler = _servers[serverId];
    if (handler == null) {
      throw const AcpMcpOuterRpcException(
        kAcpMcpServerUnavailableErrorCode,
        'MCP server is not available',
      );
    }

    final activeKey = (serverId, requestId);
    if (_activeStatelessRequests.contains(activeKey)) {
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

    _activeStatelessRequests.add(activeKey);
    try {
      final outcome = await handler.handleRequest(
        AcpMcpIncomingRequest(
          serverId: serverId,
          method: innerMethod,
          params: innerParams,
          requestId: requestId,
          sessionId: sessionId,
          toolCallId: toolCallId,
          meta: meta,
          sendNotification:
              (notifMethod, {params, meta = const <String, Object?>{}}) =>
                  sendNotificationForRequest(
                    serverId: serverId,
                    requestId: requestId,
                    method: notifMethod,
                    params: params,
                    meta: meta,
                  ),
        ),
      );
      return switch (outcome) {
        AcpMcpMessageResult(:final result, :final meta) => <String, Object?>{
          'result': result,
          if (meta.isNotEmpty) '_meta': meta,
        },
        AcpMcpMessageError(:final error, :final meta) => <String, Object?>{
          'error': error.toJson(),
          if (meta.isNotEmpty) '_meta': meta,
        },
      };
    } on AcpMcpOuterRpcException {
      rethrow;
    } on Object {
      throw const AcpMcpOuterRpcException(
        kAcpMcpBackendErrorCode,
        'MCP backend failure',
      );
    } finally {
      _activeStatelessRequests.remove(activeKey);
    }
  }

  Future<Object?> _handleStatefulMessage({
    required AcpJsonMap map,
    required String innerMethod,
    required AcpJsonMap? innerParams,
    required AcpJsonMap meta,
  }) async {
    final connectionId = AcpJson.identifier(map, 'connectionId');
    if (connectionId == null || connectionId.isEmpty) {
      throw const AcpMcpOuterRpcException(
        kAcpMcpInvalidParamsErrorCode,
        'Stateful mcp/message requires a non-empty connectionId',
      );
    }
    final serverId = _connectionToServer[connectionId];
    if (serverId == null) {
      throw const AcpMcpOuterRpcException(
        kAcpMcpInvalidParamsErrorCode,
        'Unknown MCP connectionId',
      );
    }
    final handler = _servers[serverId];
    if (handler == null) {
      throw const AcpMcpOuterRpcException(
        kAcpMcpServerUnavailableErrorCode,
        'MCP server is not available',
      );
    }
    try {
      final outcome = await handler.handleRequest(
        AcpMcpIncomingRequest(
          serverId: serverId,
          method: innerMethod,
          params: innerParams,
          connectionId: connectionId,
          meta: meta,
          sendNotification:
              (notifMethod, {params, meta = const <String, Object?>{}}) =>
                  sendNotificationForConnection(
                    connectionId: connectionId,
                    method: notifMethod,
                    params: params,
                    meta: meta,
                  ),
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
