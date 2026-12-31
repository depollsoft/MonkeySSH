import 'dart:convert';

import '../services/acp_json_rpc_connection.dart';
import 'acp_elicitation.dart';
import 'acp_updates.dart';

/// Type-tagged registry key for JSON-RPC request [id]: `n:<int>` or
/// `s:<string>`, so numeric `1` and string `"1"` never collide.
String acpPendingRequestKey(AcpRequestId id) => id is int ? 'n:$id' : 's:$id';

/// The JSON-RPC id in an [AcpPendingClientRequest.decisionKey] as JSON, or null
/// when the key holds none.
String? acpHostRequestId(String decisionKey) {
  final end = decisionKey.lastIndexOf('#');
  if (end < 2) return null;
  final id = decisionKey.substring(2, end);
  return decisionKey.startsWith('n:') ? id : jsonEncode(id);
}

/// A user-decision request retained until it is explicitly answered.
sealed class AcpPendingClientRequest {
  /// Creates a retained client request.
  AcpPendingClientRequest(this.request, {DateTime? requestedAt})
    : retainedContentBytes = utf8.encode(jsonEncode(request.params)).length,
      requestedAt = requestedAt ?? DateTime.now(),
      decisionKey = '${acpPendingRequestKey(request.id)}#${_created++}';

  static var _created = 0;

  /// Current transport-bound request responder.
  AcpJsonRpcServerRequest request;

  /// Type-preserving JSON-RPC request identifier, stable across reconnect.
  ///
  /// JSON-RPC numeric `1` and string `"1"` are distinct IDs and may be
  /// outstanding simultaneously. The tag prevents registry collisions while
  /// retaining a compact UI-safe key.
  String get id => acpPendingRequestKey(request.id);

  /// Names this one request to whatever shows it for a decision.
  ///
  /// An agent may use a request ID again once the request is answered, and
  /// on a shared bridge another device can answer it. The later request has
  /// the same [id] and a different key, so a decision made on the earlier
  /// request's card cannot answer it. Stable across a reconnect rebind, like
  /// [requestedAt].
  final String decisionKey;

  /// ACP session that owns this request, if supplied by the agent.
  String get sessionId;

  /// UTF-8 JSON size of all retained provider parameters, including metadata.
  ///
  /// Counted once for every request kind, so permissions cannot bypass the
  /// shared content budget and removal releases exactly the reserved amount.
  final int retainedContentBytes;

  /// When this request was first observed locally.
  ///
  /// Stable across a reconnect rebind: [AcpPendingRequestRegistry.register]
  /// only updates [request] on an existing entry, never replacing the object,
  /// so this always reflects the original arrival time.
  final DateTime requestedAt;
}

/// A pending `session/request_permission` request.
final class AcpPendingPermission extends AcpPendingClientRequest {
  /// Creates a pending permission request.
  AcpPendingPermission(super.request, this.permission, {super.requestedAt});

  /// Agent-provided permission details and exact selectable option IDs.
  final AcpPermissionRequest permission;

  @override
  String get sessionId => permission.sessionId;

  /// Answers with an exact option ID supplied by the agent.
  Future<void> select(String optionId) {
    if (!permission.options.any((option) => option.id == optionId)) {
      throw ArgumentError.value(
        optionId,
        'optionId',
        'Unknown permission option',
      );
    }
    return request.respond(<String, Object?>{
      'outcome': AcpSelectedPermissionOutcome(optionId).toJson(),
    });
  }

  /// Tells the agent that the pending request was cancelled.
  Future<void> cancel() => request.respond(<String, Object?>{
    'outcome': const AcpCancelledPermissionOutcome().toJson(),
  });
}

/// A write request waiting for an explicit local approval.
final class AcpPendingFileWrite extends AcpPendingClientRequest {
  /// Creates a pending file write.
  AcpPendingFileWrite({
    required AcpJsonRpcServerRequest request,
    required this.sessionId,
    required this.path,
    required this.content,
    DateTime? requestedAt,
  }) : super(request, requestedAt: requestedAt);

  @override
  final String sessionId;

  /// Normalized remote target path. This is intentionally never logged.
  final String path;

  /// UTF-8 text to write. This is intentionally never logged.
  final String content;

  Future<void>? _writing;

  /// Whether the write was started.
  ///
  /// It is started once, whatever comes of it. When the connection closes
  /// before the agent hears of that, [report] is all that is left to do.
  bool get isStarted => _writing != null;

  /// Completes this write after user approval.
  Future<void> approve(
    Future<void> Function() write, {
    required Duration timeout,
  }) async {
    if (request.isStranded) throw const AcpConnectionClosedException();
    _writing ??= write();
    await report(timeout);
  }

  /// Tells the agent that the file was written, or fails as the write did.
  ///
  /// The write goes on after [timeout], and can still be reported then.
  Future<void> report(Duration timeout) async {
    await _writing!.timeout(timeout);
    await request.respond();
  }

  /// Refuses this write without exposing the target path or content.
  Future<void> reject() => request.respondError(
    -32001,
    isStarted ? 'Request was cancelled' : 'File write was not approved',
  );
}

/// A pending `elicitation/create` request awaiting the user.
final class AcpPendingElicitation extends AcpPendingClientRequest {
  /// Creates a pending elicitation.
  AcpPendingElicitation(super.request, this.elicitation, {super.requestedAt});

  /// Parsed request. Its message, schema, and URL are never logged.
  final AcpElicitationRequest elicitation;

  /// Owning session, or empty for a request-scoped elicitation.
  @override
  String get sessionId => elicitation.scope.sessionId ?? '';

  /// Whether this request belongs to a request rather than one session.
  bool get isRequestScoped => elicitation.scope.isRequestScoped;

  /// Sends the user's submission or URL consent.
  Future<void> accept([Map<String, Object?>? content]) => request.respond(
    <String, Object?>{'action': 'accept', 'content': ?content},
  );

  /// Tells the agent the user explicitly declined.
  Future<void> decline() =>
      request.respond(const <String, Object?>{'action': 'decline'});

  /// Tells the agent the user dismissed the request without choosing.
  Future<void> cancel() =>
      request.respond(const <String, Object?>{'action': 'cancel'});
}
