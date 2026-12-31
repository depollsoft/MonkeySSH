import '../models/acp_json.dart';

/// Bidirectional byte transport used by an ACP JSON-RPC connection.
abstract interface class AcpTransport {
  /// Bytes received from the remote ACP peer.
  Stream<List<int>> get incoming;

  /// Writes a complete sequence of bytes to the remote peer. Throws
  /// [AcpTransportClosedException] without writing anything once closed.
  Future<void> write(List<int> bytes);

  /// Closes the transport and releases all resources.
  Future<void> close();
}

/// Thrown by [AcpTransport.write] when the transport has already closed, so
/// none of the frame was written.
final class AcpTransportClosedException implements Exception {
  /// Creates a closed-transport error.
  const AcpTransportClosedException([
    this.message = 'The ACP transport is closed.',
  ]);

  /// What closed.
  final String message;

  @override
  String toString() => message;
}

/// Optional decoded input for transports that already parse a JSON envelope.
///
/// Consumers subscribe to this OR [AcpTransport.incoming], not both. This avoids
/// encoding and parsing large history payloads a second time on the UI isolate.
/// Input received before subscription must be retained for either view; choosing
/// one view must not strand earlier output in the other view.
abstract interface class AcpDecodedTransport implements AcpTransport {
  /// Ordered, deeply immutable JSON objects with their encoded frame size.
  Stream<AcpDecodedFrame> get incomingFrames;
}

/// Optional decoded output for transports that wrap outbound JSON-RPC objects
/// in an outer wire envelope (such as the MonkeyMux ACP bridge).
///
/// Accepting the decoded JSON object directly lets the transport serialize the
/// wrapped envelope once instead of encoding, copying byte-by-byte, decoding,
/// and re-encoding large attachment prompts on the UI isolate.
abstract interface class AcpDecodedOutputTransport implements AcpTransport {
  /// Synchronously prepares one JSON-RPC [message] for transmission before
  /// queuing it on the write pipeline.
  ///
  /// Returns `null` if [message] exceeds [maxPayloadBytes] (excluding the
  /// trailing newline), allowing the caller to raise [AcpProtocolException]
  /// before touching the write queue or failing the connection.
  Object? prepareMessage(AcpJsonMap message, {required int maxPayloadBytes});

  /// Writes a frame previously returned by [prepareMessage].
  ///
  /// Throws [AcpTransportClosedException] without writing once closed.
  Future<void> writePreparedMessage(Object prepared);
}

/// Optional stream of remote browser-open URLs intercepted during an active
/// authentication request (for example via MonkeyMux's `$BROWSER`/`open`
/// shims).
abstract interface class AcpAuthBrowserTransport implements AcpTransport {
  /// Validated `http(s)` sign-in URLs requested by the remote agent while
  /// authenticating. Never replayed or logged.
  Stream<Uri> get authBrowserUrls;
}

/// Optional report from a transport that hands over a chat's history before
/// anything else, so that every answer waits behind it.
abstract interface class AcpHistoryTransport implements AcpTransport {
  /// How long a request may still wait after its own time is up, because the
  /// history in front of its answer is on its way. Zero when none is, or when
  /// it no longer gets any further.
  Duration get historyAllowance;
}

/// Optional for a transport that survives a break in the network and sends what
/// was lost in it again.
abstract interface class AcpResendingTransport implements AcpTransport {
  /// The requests of the connection that uses this transport.
  // The transport only asks and reports; it never hands them out.
  // ignore: avoid_setters_without_getters
  set openRequests(AcpOpenRequests requests);
}

/// The requests of one connection that have no answer yet.
abstract interface class AcpOpenRequests {
  /// Whether [requestId] still waits for its answer.
  bool isWaiting(Object requestId);

  /// Whether [requestId] still waits for its answer, and the one who made it
  /// still wants it sent although a break in the network took it.
  bool maySendAgain(Object requestId);

  /// Ends [requestId], which gets no answer: a break in the network took it.
  /// With [maybeDelivered] the far side may have got it all the same.
  void lost(Object requestId, {required bool maybeDelivered});
}

/// A decoded ACP frame. The transport must provide a deeply immutable message.
final class AcpDecodedFrame {
  /// Creates a frame with its UTF-8 size, excluding the NDJSON newline.
  const AcpDecodedFrame({
    required this.message,
    required this.byteLength,
    this.isReplay = false,
  });

  /// Whether this frame was replayed from a previous connection.
  final bool isReplay;

  /// Deeply immutable JSON object.
  final AcpJsonMap message;

  /// Encoded size used to enforce the connection's own frame limit.
  final int byteLength;
}
