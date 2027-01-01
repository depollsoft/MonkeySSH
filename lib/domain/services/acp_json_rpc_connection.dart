import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:uuid/uuid.dart';

import '../models/acp_json.dart';
import 'acp_transport.dart';

/// JSON-RPC request identifier accepted by ACP.
typedef AcpRequestId = Object;

/// Generates request identifiers for an [AcpJsonRpcConnection].
typedef AcpRequestIdFactory = AcpRequestId Function();

/// JSON-RPC error code for a cancelled request (ACP `$/cancel_request`).
const acpRequestCancelledErrorCode = -32800;

/// Protocol-level notification that cancels one outstanding request.
const acpCancelRequestMethod = r'$/cancel_request';

/// Whether a JSON-RPC request replays stored ACP session history (`session/load`
/// in ACP v1, or `session/resume` with a non-null `replayFrom` cursor in ACP v2).
///
/// Ordinary `session/resume` calls without `replayFrom` do not replay history
/// and return `false`.
bool isAcpReplayingLoadMethod(String method, Object? params) {
  if (method == 'session/load') return true;
  if (method == 'session/resume') {
    final map = AcpJson.object(params);
    return map != null && map['replayFrom'] != null;
  }
  return false;
}

/// Base class for ACP JSON-RPC failures.
sealed class AcpJsonRpcException implements Exception {
  const AcpJsonRpcException(this.message);

  /// Human-readable failure description.
  final String message;

  @override
  String toString() => 'ACP JSON-RPC error: $message';
}

/// The peer sent invalid JSON-RPC or invalid NDJSON framing.
final class AcpProtocolException extends AcpJsonRpcException {
  /// Creates a protocol error.
  const AcpProtocolException(super.message);
}

/// A JSON-RPC response contained an error object.
final class AcpRemoteException extends AcpJsonRpcException {
  /// Creates a remote JSON-RPC error.
  const AcpRemoteException({
    required this.code,
    required String message,
    this.data,
  }) : super(message);

  /// JSON-RPC error code.
  final int code;

  /// Optional error data.
  final Object? data;
}

/// A request ended as cancelled (JSON-RPC `-32800`).
///
/// Raised when the peer answers with `-32800`, and when this side cancels its
/// own in-flight request through [AcpJsonRpcConnection.cancelRequest]. It is an
/// [AcpRemoteException] so existing remote-error handling keeps working, while
/// callers that surface errors can match it and show a plain "cancelled"
/// outcome instead of a protocol failure.
final class AcpRequestCancelledException extends AcpRemoteException {
  /// Creates a cancellation error.
  const AcpRequestCancelledException({
    super.message = 'Request cancelled',
    super.data,
    this.cancelledLocally = false,
  }) : super(code: acpRequestCancelledErrorCode);

  /// Whether this side cancelled the request before any peer response.
  final bool cancelledLocally;
}

/// Lets a caller cancel one request issued with [AcpJsonRpcConnection.request].
///
/// Pass a fresh instance per request. Cancelling fails the request's future
/// with a locally cancelled [AcpRequestCancelledException] and sends a
/// best-effort `$/cancel_request` so the peer can stop its work.
final class AcpRequestCancellation {
  /// Creates an unbound cancellation handle.
  AcpRequestCancellation();

  Object? _owner;
  void Function()? _onCancel;
  var _cancelled = false;

  /// Whether [cancel] has been called.
  bool get isCancelled => _cancelled;

  /// Cancels the bound request, if it is still pending. Idempotent.
  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    final onCancel = _onCancel;
    _owner = null;
    _onCancel = null;
    onCancel?.call();
  }

  void _bind(Object owner, void Function() onCancel) {
    _owner = owner;
    _onCancel = onCancel;
  }

  void _unbind(Object owner) {
    if (!identical(_owner, owner)) return;
    _owner = null;
    _onCancel = null;
  }
}

/// A request did not receive a response before its deadline.
final class AcpRequestTimeoutException extends AcpJsonRpcException {
  /// Creates a timeout error.
  const AcpRequestTimeoutException(this.id, this.method, Duration timeout)
    : super('Request $method ($id) timed out after $timeout');

  /// Timed-out request identifier.
  final AcpRequestId id;

  /// Timed-out method.
  final String method;
}

/// A break in the network took a request, and it was not sent again.
final class AcpRequestLostException extends AcpJsonRpcException {
  /// Creates a lost-request error.
  const AcpRequestLostException({required this.maybeDelivered})
    : super(
        maybeDelivered
            ? 'The connection broke before an answer came'
            : 'The request did not reach the peer',
      );

  /// Whether the peer may have got the request all the same. If not, sending
  /// it again cannot repeat anything.
  final bool maybeDelivered;
}

/// The connection closed while work was pending.
final class AcpConnectionClosedException extends AcpJsonRpcException {
  /// Creates a connection-closed error.
  const AcpConnectionClosedException([super.message = 'Connection closed']);
}

/// A received JSON-RPC notification.
final class AcpJsonRpcNotification {
  /// Creates a JSON-RPC notification.
  const AcpJsonRpcNotification({
    required this.method,
    required this.params,
    required this.raw,
    this.isReplay = false,
  });

  /// Whether the transport replayed this notification.
  final bool isReplay;

  /// Notification method.
  final String method;

  /// Optional notification parameters.
  final Object? params;

  /// Complete notification object.
  final AcpJsonMap raw;
}

/// A received JSON-RPC request that must be answered by the client.
final class AcpJsonRpcServerRequest {
  AcpJsonRpcServerRequest._({
    required this.byteLength,
    required this.id,
    required this.method,
    required this.params,
    required this.raw,
    required Future<void> Function(Object? result) respond,
    required Future<void> Function(int code, String message, Object? data)
    respondError,
    required bool Function() isClosed,
    void Function(AcpJsonRpcServerRequest request)? onAnswered,
  }) : _respond = respond,
       _respondError = respondError,
       _isClosed = isClosed,
       _onAnswered = onAnswered;

  /// Encoded frame size for bounded request buffering.
  final int byteLength;

  /// Request identifier.
  final AcpRequestId id;

  /// Request method.
  final String method;

  /// Optional request parameters.
  final Object? params;

  /// Complete request object.
  final AcpJsonMap raw;

  final Future<void> Function(Object? result) _respond;
  final Future<void> Function(int code, String message, Object? data)
  _respondError;
  final bool Function() _isClosed;
  final void Function(AcpJsonRpcServerRequest request)? _onAnswered;
  final _cancellation = Completer<void>();
  var _answered = false;
  var _cancelledByPeer = false;

  /// Whether a response (including a cancellation error) has been sent.
  bool get isAnswered => _answered;

  /// Whether the connection closed before this was answered. The next one can
  /// take it over; see [AcpJsonRpcConnection.adoptInboundRequest].
  bool get isStranded => !_answered && _isClosed();

  /// Whether the peer withdrew this request, with `$/cancel_request` or
  /// through [AcpJsonRpcConnection.withdrawInboundRequest].
  ///
  /// The connection has already answered a cancelled one with `-32800`, and
  /// a withdrawn one needs no answer; later [respond] and [respondError]
  /// calls are silently ignored so slow work that finishes afterward never
  /// double-answers.
  bool get isCancelled => _cancelledByPeer;

  /// Completes when the peer cancels this request. Never errors.
  Future<void> get cancelled => _cancellation.future;

  /// Responds successfully exactly once.
  ///
  /// Fails with [AcpConnectionClosedException] and leaves the request
  /// unanswered when it [isStranded].
  Future<void> respond([Object? result]) {
    if (_cancelledByPeer) return Future<void>.value();
    if (isStranded) return Future<void>.error(_closedException);
    _markAnswered();
    return _unlessClosed(_respond(result));
  }

  /// Responds with a JSON-RPC error exactly once. See [respond].
  Future<void> respondError(int code, String message, {Object? data}) {
    if (_cancelledByPeer) return Future<void>.value();
    if (isStranded) return Future<void>.error(_closedException);
    _markAnswered();
    return _unlessClosed(_respondError(code, message, data));
  }

  /// Answers with `-32800` because this side abandoned the request.
  Future<void> respondCancelled() =>
      respondError(acpRequestCancelledErrorCode, 'Request cancelled');

  Future<void> _cancelFromPeer() {
    if (_answered) return Future<void>.value();
    _markAnswered();
    _cancelledByPeer = true;
    _cancellation.complete();
    return _respondError(
      acpRequestCancelledErrorCode,
      'Request cancelled',
      null,
    );
  }

  void _withdraw() {
    if (_answered) return;
    _markAnswered();
    _cancelledByPeer = true;
    _cancellation.complete();
  }

  static const _closedException = AcpConnectionClosedException();

  /// Takes the answer back when the connection closed while it [waited] behind
  /// other output, so that none of it went out.
  Future<void> _unlessClosed(Future<void> waited) => waited.onError<Object>(
    (_, stack) {
      _answered = false;
      Error.throwWithStackTrace(_closedException, stack);
    },
    test: (error) =>
        error is AcpConnectionClosedException ||
        error is AcpTransportClosedException,
  );

  void _markAnswered() {
    if (_answered) throw StateError('JSON-RPC request was already answered');
    _answered = true;
    _onAnswered?.call(this);
  }
}

final class _PendingResponse {
  _PendingResponse({
    required this.id,
    required this.completer,
    required this.timer,
    this.cancellation,
    this.onWriteStarted,
    this.onResult,
    this.onError,
    this.maySendAgain,
    this.loadingSessionId,
  });

  final String? loadingSessionId;
  final AcpRequestId id;
  final Completer<Object?> completer;

  /// Ends the wait for the answer. Replaced when the wait is extended.
  Timer? timer;
  final AcpRequestCancellation? cancellation;
  final void Function()? onWriteStarted;
  final void Function(Object? result)? onResult;
  final void Function(Object error)? onError;
  final bool Function()? maySendAgain;

  /// Whether the request's frame started reaching the peer. A request that
  /// expires while still queued is never written, so the peer needs no
  /// `$/cancel_request` for it.
  bool writeStarted = false;

  var _written = false;

  /// Reports, once, that the peer may have the request.
  void markWritten() {
    if (_written) return;
    _written = true;
    onWriteStarted?.call();
  }
}

/// Default bounded ACP JSON-RPC frame size, large enough for a 10 MiB image
/// after base64 expansion and JSON envelope overhead.
const acpJsonRpcDefaultMaxFrameBytes = 20 * 1024 * 1024;

/// Reusable NDJSON JSON-RPC 2.0 connection for ACP.
final class AcpJsonRpcConnection implements AcpOpenRequests {
  /// Starts a connection over [transport].
  AcpJsonRpcConnection({
    required AcpTransport transport,
    this.defaultRequestTimeout = const Duration(seconds: 30),
    this.maxFrameSize = acpJsonRpcDefaultMaxFrameBytes,
    AcpRequestIdFactory? requestIdFactory,
  }) : _transport = transport,
       _requestIdFactory = requestIdFactory ?? const Uuid().v4 {
    if (maxFrameSize <= 0) {
      throw ArgumentError.value(maxFrameSize, 'maxFrameSize');
    }
    if (transport is AcpResendingTransport) transport.openRequests = this;
    _incomingSubscription = transport is AcpDecodedTransport
        ? transport.incomingFrames.listen(
            _handleDecodedFrame,
            onError: _handleTransportError,
            onDone: _handleTransportDone,
            cancelOnError: false,
          )
        : transport.incoming.listen(
            _handleBytes,
            onError: _handleTransportError,
            onDone: _handleTransportDone,
            cancelOnError: false,
          );
  }

  /// Default deadline applied to requests.
  final Duration defaultRequestTimeout;

  /// Maximum UTF-8 size of one JSON frame, excluding its LF or CRLF delimiter.
  final int maxFrameSize;

  final AcpTransport _transport;
  final AcpRequestIdFactory _requestIdFactory;
  final _frameBytes = BytesBuilder(copy: false);

  /// True up to the load response frame (v1 `session/load` or v2 replaying
  /// `session/resume`), including within one transport read.
  bool isLoadingSession(String id) =>
      _pending.values.any((request) => request.loadingSessionId == id);

  /// The id of the pending replaying history-load request for session [id], if
  /// any (`session/load` or `session/resume` with `replayFrom`).
  AcpRequestId? loadRequestId(String id) {
    for (final request in _pending.values) {
      if (request.loadingSessionId == id) return request.id;
    }
    return null;
  }

  final _pending = <AcpRequestId, _PendingResponse>{};
  // Unanswered peer requests by their exact JSON-RPC id. Dart map keys keep
  // numeric `1` and string `"1"` distinct, matching JSON-RPC identity.
  final _inboundRequests = <AcpRequestId, AcpJsonRpcServerRequest>{};
  final _notifications = StreamController<AcpJsonRpcNotification>.broadcast(
    sync: true,
  );
  final _serverRequests = StreamController<AcpJsonRpcServerRequest>.broadcast(
    sync: true,
  );
  final _unclaimedResponses = StreamController<AcpJsonMap>.broadcast(
    sync: true,
  );
  final _errors = StreamController<AcpJsonRpcException>.broadcast(sync: true);
  late final StreamSubscription<Object?> _incomingSubscription;
  Future<void> _writeTail = Future<void>.value();
  Future<void>? _closeFuture;
  var _closed = false;

  /// Received JSON-RPC notifications.
  Stream<AcpJsonRpcNotification> get notifications => _notifications.stream;

  /// Received server-to-client JSON-RPC requests.
  Stream<AcpJsonRpcServerRequest> get serverRequests => _serverRequests.stream;

  /// Responses to requests this connection has none of open: on a transport
  /// shared with other clients, the answers to theirs, and the ones to requests
  /// sent before this client connected.
  Stream<AcpJsonMap> get unclaimedResponses => _unclaimedResponses.stream;

  /// Protocol and transport failures observed by the connection.
  Stream<AcpJsonRpcException> get errors => _errors.stream;

  /// Whether the connection has closed.
  bool get isClosed => _closed;

  /// Sends a request and awaits its result.
  ///
  /// When the deadline passes, the request fails with
  /// [AcpRequestTimeoutException] and a best-effort `$/cancel_request` asks the
  /// peer to stop working on it. [cancellation] lets the caller cancel it
  /// explicitly; see [cancelRequest]. Requests that expire or are cancelled
  /// before their queued write begins are not sent, and need no cancel.
  ///
  /// [onWriteStarted] runs once the transport has taken the frame, or failed
  /// partway through writing it. A request that fails without it never left
  /// this side: the connection or transport was already closed, the frame
  /// was too large, or it closed while the write was queued.
  ///
  /// A transport that survives a break in the network sends a request that was
  /// lost in it again, while it waits here and [maySendAgain], when provided,
  /// allows it. Otherwise it fails with [AcpRequestLostException].
  ///
  /// [onResult] and [onError], when provided, run synchronously as soon as a
  /// JSON-RPC response frame for this request is decoded, before later frames
  /// in the same transport read are dispatched.
  Future<Object?> request(
    String method, {
    Object? params,
    Duration? timeout,
    AcpRequestId? id,
    bool noTimeout = false,
    AcpRequestCancellation? cancellation,
    void Function(AcpRequestId requestId)? onRequestId,
    void Function()? onWriteStarted,
    void Function(Object? result)? onResult,
    void Function(Object error)? onError,
    bool Function()? maySendAgain,
  }) {
    _ensureOpen();
    final requestId = id ?? _requestIdFactory();
    if (requestId is! String && requestId is! int) {
      throw ArgumentError.value(
        requestId,
        'id',
        'JSON-RPC IDs must be strings or integers',
      );
    }
    if (_pending.containsKey(requestId)) {
      throw StateError('Duplicate JSON-RPC request ID: $requestId');
    }
    if (cancellation?.isCancelled ?? false) {
      return Future<Object?>.error(
        const AcpRequestCancelledException(cancelledLocally: true),
      );
    }
    onRequestId?.call(requestId);
    final completer = Completer<Object?>();
    final effectiveTimeout = noTimeout
        ? null
        : timeout ?? defaultRequestTimeout;
    late final _PendingResponse pending;
    void expire() {
      // An answer cannot overtake the chat's history. While that is on its
      // way, the time says nothing about the peer.
      final transport = _transport;
      final allowance = transport is AcpHistoryTransport
          ? transport.historyAllowance
          : Duration.zero;
      if (allowance > Duration.zero) {
        pending.timer = Timer(allowance, expire);
        return;
      }
      if (!_removePending(pending)) return;
      pending.completer.completeError(
        AcpRequestTimeoutException(requestId, method, effectiveTimeout!),
      );
      if (pending.writeStarted) _sendCancelRequest(requestId);
    }

    final timer = effectiveTimeout == null
        ? null
        : Timer(effectiveTimeout, expire);
    pending = _PendingResponse(
      id: requestId,
      completer: completer,
      loadingSessionId: isAcpReplayingLoadMethod(method, params)
          ? AcpJson.identifier(AcpJson.object(params) ?? const {}, 'sessionId')
          : null,
      timer: timer,
      cancellation: cancellation,
      onWriteStarted: onWriteStarted,
      onResult: onResult,
      onError: onError,
      maySendAgain: maySendAgain,
    );
    _pending[requestId] = pending;
    cancellation?._bind(pending, () => cancelRequest(requestId));
    unawaited(
      _writeMessage(<String, Object?>{
        'jsonrpc': '2.0',
        'id': requestId,
        'method': method,
        'params': ?params,
      }, pending: pending).catchError((Object error, StackTrace stackTrace) {
        if (_removePending(pending)) {
          pending.completer.completeError(error, stackTrace);
        }
      }),
    );
    return completer.future;
  }

  /// Sends a JSON-RPC notification.
  Future<void> notify(String method, {Object? params}) {
    _ensureOpen();
    return _writeMessage(<String, Object?>{
      'jsonrpc': '2.0',
      'method': method,
      'params': ?params,
    });
  }

  /// Cancels an in-flight request this side issued.
  ///
  /// The request's future fails immediately with a locally cancelled
  /// [AcpRequestCancelledException], and a best-effort `$/cancel_request` asks
  /// the peer to stop. A request still queued behind other writes is dropped
  /// instead. Any late peer response for [id] is ignored. Returns whether a
  /// pending request with exactly [id] (type included) was found.
  bool cancelRequest(AcpRequestId id) {
    final pending = _pending[id];
    if (pending == null || !_removePending(pending)) return false;
    if (!pending.completer.isCompleted) {
      pending.completer.completeError(
        const AcpRequestCancelledException(cancelledLocally: true),
      );
    }
    if (pending.writeStarted) _sendCancelRequest(id);
    return true;
  }

  @override
  bool isWaiting(AcpRequestId requestId) => _pending.containsKey(requestId);

  @override
  bool maySendAgain(AcpRequestId requestId) {
    final pending = _pending[requestId];
    return pending != null && (pending.maySendAgain?.call() ?? true);
  }

  @override
  void lost(AcpRequestId requestId, {required bool maybeDelivered}) {
    final pending = _pending[requestId];
    if (pending == null || !_removePending(pending)) return;
    final error = AcpRequestLostException(maybeDelivered: maybeDelivered);
    _invokePendingErrorCallback(pending, error);
    if (!pending.completer.isCompleted) pending.completer.completeError(error);
  }

  void _sendCancelRequest(AcpRequestId id) {
    if (_closed) return;
    unawaited(
      notify(
        acpCancelRequestMethod,
        params: <String, Object?>{'requestId': id},
      ).then<void>((_) {}, onError: (Object _, StackTrace _) {}),
    );
  }

  /// Closes the connection and fails all pending requests.
  Future<void> close() => _terminate(const AcpConnectionClosedException());

  void _handleBytes(List<int> bytes) {
    if (_closed) return;
    final chunk = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    var start = 0;
    while (start < chunk.length) {
      final end = chunk.indexOf(0x0a, start);
      final segmentEnd = end < 0 ? chunk.length : end;
      if (segmentEnd > start) {
        _frameBytes.add(Uint8List.sublistView(chunk, start, segmentEnd));
        // A trailing CR may be the first byte of a split CRLF delimiter.
        final trailingCr = chunk[segmentEnd - 1] == 0x0d ? 1 : 0;
        if (!_validateIncomingFrameSize(_frameBytes.length - trailingCr)) {
          return;
        }
      }
      if (end < 0) return;
      var frame = _frameBytes.takeBytes();
      if (frame.isNotEmpty && frame.last == 0x0d) {
        frame = Uint8List.sublistView(frame, 0, frame.length - 1);
      }
      if (frame.isNotEmpty) _handleFrame(frame);
      if (_closed) return;
      start = end + 1;
    }
  }

  void _handleFrame(List<int> bytes) {
    late final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes, allowMalformed: false));
    } on FormatException {
      _protocolFailure(const AcpProtocolException('Invalid ACP JSON frame'));
      return;
    }
    _handleMessage(AcpJson.object(decoded), bytes.length);
  }

  void _handleDecodedFrame(AcpDecodedFrame frame) {
    if (_closed) return;
    if (!_validateIncomingFrameSize(frame.byteLength)) return;
    _handleMessage(
      frame.message,
      frame.byteLength,
      immutable: true,
      isReplay: frame.isReplay,
    );
  }

  bool _validateIncomingFrameSize(int byteLength) {
    if (byteLength >= 0 && byteLength <= maxFrameSize) return true;
    _protocolFailure(
      AcpProtocolException(
        'ACP frame exceeds maximum size of $maxFrameSize bytes',
      ),
    );
    return false;
  }

  void _handleMessage(
    AcpJsonMap? message,
    int byteLength, {
    bool immutable = false,
    bool isReplay = false,
  }) {
    if (message == null || message['jsonrpc'] != '2.0') {
      _protocolFailure(
        const AcpProtocolException('Invalid JSON-RPC 2.0 message'),
      );
      return;
    }
    final method = AcpJson.string(message, 'method');
    final id = message['id'];
    if (method != null) {
      if (id == null) {
        if (method == acpCancelRequestMethod) {
          // Answer before listeners see the notification so they observe the
          // request as already cancelled.
          _handlePeerCancel(message['params']);
        }
        _notifications.add(
          AcpJsonRpcNotification(
            isReplay: isReplay,
            method: method,
            params: message['params'],
            raw: immutable ? message : AcpJson.immutableObject(message),
          ),
        );
        return;
      }
      if (id is! String && id is! int) {
        _protocolFailure(
          const AcpProtocolException('Invalid JSON-RPC request ID'),
        );
        return;
      }
      _serverRequests.add(
        _trackInbound(
          id: id,
          method: method,
          params: message['params'],
          raw: immutable ? message : AcpJson.immutableObject(message),
          byteLength: byteLength,
        ),
      );
      return;
    }
    if (id is! String && id is! int) {
      _protocolFailure(
        const AcpProtocolException('Invalid JSON-RPC response ID'),
      );
      return;
    }
    final pending = _pending.remove(id);
    if (pending == null) {
      _unclaimedResponses.add(message);
      return;
    }
    pending.timer?.cancel();
    pending.cancellation?._unbind(pending);
    // An answer proves the request arrived, even if it came back before the
    // transport's write returned.
    pending.markWritten();
    final error = AcpJson.objectField(message, 'error');
    if (error != null) {
      final code = AcpJson.integer(error, 'code');
      if (code == null) {
        const protocolError = AcpProtocolException(
          'JSON-RPC error response has an invalid code',
        );
        _invokePendingErrorCallback(pending, protocolError);
        if (!pending.completer.isCompleted) {
          pending.completer.completeError(protocolError);
        }
        _protocolFailure(protocolError);
        return;
      }
      final errorMessage = AcpJson.string(error, 'message') ?? 'Remote error';
      final rpcError = code == acpRequestCancelledErrorCode
          ? AcpRequestCancelledException(
              message: errorMessage,
              data: error['data'],
            )
          : AcpRemoteException(
              code: code,
              message: errorMessage,
              data: error['data'],
            );
      _invokePendingErrorCallback(pending, rpcError);
      if (!pending.completer.isCompleted) {
        pending.completer.completeError(rpcError);
      }
      return;
    }
    if (!message.containsKey('result')) {
      const protocolError = AcpProtocolException(
        'JSON-RPC response has neither result nor error',
      );
      _invokePendingErrorCallback(pending, protocolError);
      if (!pending.completer.isCompleted) {
        pending.completer.completeError(protocolError);
      }
      return;
    }
    final result = message['result'];
    if (pending.onResult case final onResult?) {
      try {
        onResult(result);
      } on Object catch (error, stackTrace) {
        if (!pending.completer.isCompleted) {
          pending.completer.completeError(error, stackTrace);
        }
        return;
      }
    }
    if (!pending.completer.isCompleted) {
      pending.completer.complete(result);
    }
  }

  AcpJsonRpcServerRequest _trackInbound({
    required AcpRequestId id,
    required String method,
    required Object? params,
    required AcpJsonMap raw,
    required int byteLength,
  }) => _inboundRequests[id] = AcpJsonRpcServerRequest._(
    byteLength: byteLength,
    id: id,
    method: method,
    params: params,
    raw: raw,
    respond: (result) => _writeMessage(<String, Object?>{
      'jsonrpc': '2.0',
      'id': id,
      'result': result,
    }),
    respondError: (code, errorMessage, data) => _writeMessage(<String, Object?>{
      'jsonrpc': '2.0',
      'id': id,
      'error': <String, Object?>{
        'code': code,
        'message': errorMessage,
        'data': ?data,
      },
    }),
    isClosed: () => _closed,
    onAnswered: (answered) {
      if (identical(_inboundRequests[answered.id], answered)) {
        _inboundRequests.remove(answered.id);
      }
    },
  );

  /// Takes over the unanswered [request] that came on an earlier connection
  /// to the same peer, and returns the one to answer instead.
  ///
  /// For a peer that outlives the connection and does not send again what it
  /// had delivered. It is not reported on [serverRequests], and the peer can
  /// withdraw it like any other. Returns null when the peer has used the id on
  /// this connection: [serverRequests] reports that request.
  AcpJsonRpcServerRequest? adoptInboundRequest(
    AcpJsonRpcServerRequest request,
  ) => _inboundRequests.containsKey(request.id)
      ? null
      : _trackInbound(
          id: request.id,
          method: request.method,
          params: request.params,
          raw: request.raw,
          byteLength: request.byteLength,
        );

  void _invokePendingErrorCallback(_PendingResponse pending, Object error) {
    if (pending.onError case final onError?) {
      try {
        onError(error);
      } on Object catch (callbackError, stackTrace) {
        if (!pending.completer.isCompleted) {
          pending.completer.completeError(callbackError, stackTrace);
        }
      }
    }
  }

  bool _removePending(_PendingResponse pending) {
    // An ID may have been reused since this request's callback was scheduled.
    if (!identical(_pending[pending.id], pending)) return false;
    _pending.remove(pending.id);
    pending.timer?.cancel();
    pending.cancellation?._unbind(pending);
    return true;
  }

  /// Withdraws the unanswered peer request [id] without answering it, and
  /// reports whether there was one.
  ///
  /// For a transport shared with other clients, whose far side reports that
  /// another client answered the request or serves it now. The request then
  /// reads as cancelled by the peer.
  bool withdrawInboundRequest(AcpRequestId id) {
    final request = _inboundRequests.remove(id);
    if (request == null) return false;
    request._withdraw();
    return true;
  }

  void _handlePeerCancel(Object? params) {
    final requestId = AcpJson.object(params)?['requestId'];
    // Only exact JSON-RPC ids match: a numeric 1 never cancels request "1".
    if (requestId is! String && requestId is! int) return;
    final request = _inboundRequests.remove(requestId);
    if (request == null) return;
    unawaited(
      request._cancelFromPeer().then<void>(
        (_) {},
        onError: (Object _, StackTrace _) {},
      ),
    );
  }

  Future<void> _writeMessage(
    AcpJsonMap message, {
    _PendingResponse? pending,
  }) async {
    _ensureOpen();
    final decodedOutput = _transport is AcpDecodedOutputTransport
        ? _transport
        : null;
    Object? preparedMessage;
    Uint8List? bytes;
    if (decodedOutput != null) {
      preparedMessage = decodedOutput.prepareMessage(
        message,
        maxPayloadBytes: maxFrameSize,
      );
      if (preparedMessage == null) {
        throw AcpProtocolException(
          'ACP frame exceeds maximum size of $maxFrameSize bytes',
        );
      }
    } else {
      bytes = utf8.encode('${jsonEncode(message)}\n');
      if (bytes.length - 1 > maxFrameSize) {
        throw AcpProtocolException(
          'ACP frame exceeds maximum size of $maxFrameSize bytes',
        );
      }
    }
    final operation = _writeTail.then<void>((_) async {
      _ensureOpen();
      // A request may expire while waiting for an earlier write. Check the
      // pending object as well as its ID because callers can reuse expired IDs.
      if (pending != null) {
        if (!identical(_pending[pending.id], pending)) return;
        pending.writeStarted = true;
      }
      try {
        if (decodedOutput != null) {
          await decodedOutput.writePreparedMessage(preparedMessage!);
        } else {
          await _transport.write(bytes!);
        }
      } on AcpTransportClosedException {
        // The transport closed before this frame, so none of it went out.
        rethrow;
      } on Object {
        // Part of the frame may have gone out before the write failed.
        pending?.markWritten();
        rethrow;
      }
      pending?.markWritten();
    });
    _writeTail = operation.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    unawaited(operation.then<void>((_) {}, onError: _handleTransportError));
    return operation;
  }

  void _handleTransportError(Object error, StackTrace stackTrace) {
    if (_closed) return;
    final reason = AcpConnectionClosedException('ACP transport failed: $error');
    final termination = _terminate(reason, stackTrace);
    if (!_errors.isClosed) _errors.add(reason);
    unawaited(termination);
  }

  void _handleTransportDone() {
    if (_frameBytes.isNotEmpty) {
      _protocolFailure(
        const AcpProtocolException('ACP transport closed mid-frame'),
      );
      return;
    }
    unawaited(
      _terminate(const AcpConnectionClosedException('ACP transport closed')),
    );
  }

  void _protocolFailure(AcpProtocolException error) {
    final termination = _terminate(error);
    if (!_errors.isClosed) _errors.add(error);
    unawaited(termination);
  }

  Future<void> _terminate(
    AcpJsonRpcException reason, [
    StackTrace? stackTrace,
  ]) => _closeFuture ??= _performTermination(reason, stackTrace);

  Future<void> _performTermination(
    AcpJsonRpcException reason,
    StackTrace? stackTrace,
  ) async {
    if (_closed) return;
    _closed = true;
    for (final pending in _pending.values) {
      pending.timer?.cancel();
      pending.cancellation?._unbind(pending);
      if (!pending.completer.isCompleted) {
        pending.completer.completeError(reason, stackTrace);
      }
    }
    _pending.clear();
    _inboundRequests.clear();
    await _incomingSubscription.cancel();
    try {
      await _transport.close();
    } on Object {
      // The connection is already terminal; transport cleanup is best-effort.
    }
    await _notifications.close();
    await _serverRequests.close();
    await _unclaimedResponses.close();
    await _errors.close();
  }

  void _ensureOpen() {
    if (_closed) throw const AcpConnectionClosedException();
  }
}
