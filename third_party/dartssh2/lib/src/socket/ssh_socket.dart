import 'dart:async';
import 'dart:typed_data';

import 'package:dartssh2/src/socket/ssh_socket_js.dart'
    if (dart.library.io) 'package:dartssh2/src/socket/ssh_socket_io.dart';

abstract class SSHSocket {
  /// Connects using the platform native socket transport.
  ///
  /// On web platforms this throws [UnsupportedError] because browsers do not
  /// provide raw TCP sockets.
  static Future<SSHSocket> connect(
    String host,
    int port, {
    Duration? timeout,
  }) async {
    return await connectNativeSocket(host, port, timeout: timeout);
  }

  Stream<Uint8List> get stream;

  StreamSink<List<int>> get sink;

  /// A future that will complete when the consumer closes, or when an error occurs.
  Future<void> get done;

  /// Closes the socket, returning the same future as [done].
  Future<void> close();

  void destroy();

  /// Force flush any buffered outgoing data.
  Future<void> flush() async {}
}

/// MonkeySSH patch: the [SSHSocket.sink] of a socket that tells when it falls
/// behind.
///
/// Nothing can overtake bytes that are already in the sink. A sender with a lot
/// of data therefore waits for [drained] after each packet, so that a typed key
/// or a keepalive goes out next instead of behind all of it.
class SSHPacedSink implements StreamSink<List<int>> {
  /// Passes everything on to a plain sink. The second argument is what [drained]
  /// returns for this one, and [onAdd] is told the length of each [add].
  SSHPacedSink(this._sink, this._drained,
      {void Function(int length)? onAdd, this.writeHalfClosed})
      : _onAdd = onAdd;

  final StreamSink<List<int>> _sink;
  final Future<void>? Function() _drained;
  final void Function(int length)? _onAdd;

  /// For SSH over a jump host, the local end closed only for writing.
  final Future<void>? writeHalfClosed;

  /// Completes once everything given to [sink] has been passed on, and never if
  /// the connection ends first. Null if there is nothing to wait for, or if
  /// [sink] does not tell.
  static Future<void>? drained(StreamSink<List<int>> sink) =>
      sink is SSHPacedSink ? sink._drained() : null;

  @override
  void add(List<int> data) {
    _sink.add(data);
    _onAdd?.call(data.length);
  }

  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _sink.addError(error, stackTrace);

  @override
  Future<void> addStream(Stream<List<int>> stream) => _sink.addStream(
        stream.map((data) {
          _onAdd?.call(data.length);
          return data;
        }),
      );

  @override
  Future<void> close() => _sink.close();

  @override
  Future<void> get done => _sink.done;
}
