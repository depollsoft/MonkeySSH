import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/src/socket/ssh_socket.dart';

Future<SSHSocket> connectNativeSocket(
  String host,
  int port, {
  Duration? timeout,
}) async {
  final socket = await Socket.connect(host, port, timeout: timeout);
  try {
    socket.setOption(SocketOption.tcpNoDelay, true);
  } on SocketException {
    // Ignore on platforms/sockets that do not support TCP_NODELAY.
  }
  return SSHNativeSocket(socket);
}

/// An [SSHSocket] over a TCP connection.
///
/// MonkeySSH patch: writes go through a stream of our own instead of
/// [Socket.add], which takes any amount and does not tell how much still waits.
/// [Socket.addStream] pauses that stream while the system takes no more.
class SSHNativeSocket implements SSHSocket {
  final Socket _socket;

  SSHNativeSocket(this._socket) {
    _limitUnsentBytes(_socket);
    // As with a plain socket, an error counts only if someone listens.
    _done.future.ignore();
    _socket
        .addStream(_outgoing.stream)
        .then((_) => _socket.close())
        .then((_) => _finish(), onError: _fail);
    _socket.done.then((_) => _finish(), onError: _fail);
  }

  late final _outgoing = StreamController<List<int>>(
    sync: true,
    onResume: _releaseDrained,
  );

  final _done = Completer<void>();

  Completer<void>? _drained;

  /// Like [_drained], but ends with the connection too.
  Completer<void>? _flushed;

  /// How much the system may hold that TCP cannot send yet. Without a limit,
  /// Linux keeps up to 4 MiB, which takes longer to send than any key should
  /// wait. Small enough for that, large enough to keep a fast link busy.
  static const _maxUnsentBytes = 16 * 1024;

  /// Sets `TCP_NOTSENT_LOWAT`, which Windows does not have.
  ///
  /// Not on iOS and macOS. There a write still fills the whole send buffer, and
  /// the option only delays the next one until this little is left, which a
  /// busy app would miss and leave a fast link idle.
  static void _limitUnsentBytes(Socket socket) {
    if (!Platform.isAndroid && !Platform.isLinux) return;
    const ipprotoTcp = 6;
    const tcpNotsentLowat = 25;
    try {
      socket.setRawOption(
        RawSocketOption.fromInt(ipprotoTcp, tcpNotsentLowat, _maxUnsentBytes),
      );
    } on Exception {
      // Without the limit only the system's own buffer is ahead of a key.
    }
  }

  void _releaseDrained() {
    _drained?.complete();
    _drained = null;
    _releaseFlushed();
  }

  void _releaseFlushed() {
    _flushed?.complete();
    _flushed = null;
  }

  void _finish() {
    if (!_done.isCompleted) _done.complete();
    _releaseFlushed();
  }

  void _fail(Object error, StackTrace stackTrace) {
    if (!_done.isCompleted) _done.completeError(error, stackTrace);
    _releaseFlushed();
  }

  @override
  Stream<Uint8List> get stream => _socket;

  @override
  late final StreamSink<List<int>> sink = _SocketSink(
    this,
    _outgoing.sink,
    () => _outgoing.isPaused && !_done.isCompleted
        ? (_drained ??= Completer<void>()).future
        : null,
  );

  @override
  Future<void> close() {
    unawaited(_outgoing.close());
    return done;
  }

  @override
  Future<void> get done => _done.future;

  @override
  void destroy() {
    _socket.destroy();
  }

  @override
  Future<void> flush() async {
    if (_outgoing.isPaused && !_done.isCompleted) {
      await (_flushed ??= Completer<void>()).future;
    }
    // Reports what went wrong with the bytes that were still waiting.
    if (_done.isCompleted) await done;
  }

  @override
  String toString() {
    final address = '${_socket.remoteAddress.host}:${_socket.remotePort}';
    return 'SSHNativeSocket($address)';
  }
}

/// The sink of [SSHNativeSocket], which ends with the connection and not with
/// the stream that feeds it.
class _SocketSink extends SSHPacedSink {
  _SocketSink(this._socket, super._sink, super._drained);

  final SSHNativeSocket _socket;

  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    await Future.any([super.addStream(stream), done]);
    // A connection that ends meanwhile either leaves the stream paused or
    // cancels it, which by itself is no error.
    if (!_socket._outgoing.hasListener) await done;
  }

  @override
  Future<void> close() => _socket.close();

  @override
  Future<void> get done => _socket.done;
}
