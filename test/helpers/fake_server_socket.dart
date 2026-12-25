// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:io';

/// A listener whose accept stream the test can fail, like iOS reclaiming it.
class FakeServerSocket extends Stream<Socket> implements ServerSocket {
  FakeServerSocket(this.port);

  // Ended by the test, or left open when the test finishes.
  // ignore: close_sinks
  final connections = StreamController<Socket>();

  @override
  final int port;

  @override
  InternetAddress get address => InternetAddress.loopbackIPv4;

  @override
  StreamSubscription<Socket> listen(
    void Function(Socket event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => connections.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  Future<ServerSocket> close() async => this;
}
