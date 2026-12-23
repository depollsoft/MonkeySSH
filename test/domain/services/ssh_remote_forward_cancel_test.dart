// ignore_for_file: implementation_imports

import 'dart:async';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:dartssh2/src/message/msg_request.dart';
import 'package:dartssh2/src/ssh_client.dart' show clientTestHooks;
import 'package:dartssh2/src/ssh_message.dart';
import 'package:dartssh2/src/ssh_transport.dart' show transportTestHooks;
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';

class _LoopbackTestSshSocket implements SSHSocket {
  _LoopbackTestSshSocket() {
    _sink.stream.listen((chunk) {
      sentChunks.add(Uint8List.fromList(chunk));
    });
  }

  final _stream = StreamController<Uint8List>();
  // ignore: close_sinks, closed in close()/destroy()
  final _sink = StreamController<List<int>>();
  final _done = Completer<void>();
  final List<Uint8List> sentChunks = <Uint8List>[];
  bool isClosed = false;

  @override
  Stream<Uint8List> get stream => _stream.stream;

  @override
  StreamSink<List<int>> get sink => _sink.sink;

  @override
  Future<void> get done => _done.future;

  @override
  Future<void> close() async {
    if (isClosed) return;
    isClosed = true;
    await _sink.close();
    await _stream.close();
    if (!_done.isCompleted) _done.complete();
  }

  @override
  void destroy() {
    unawaited(close());
  }

  @override
  Future<void> flush() async {}
}

SSHClient _authenticatedTestClient(_LoopbackTestSshSocket socket) {
  final client = SSHClient(
    socket,
    username: 'tester',
    disableHostkeyVerification: true,
    keepAliveInterval: null,
  );
  client.authenticated.ignore();
  client.done.ignore();
  final hooks = clientTestHooks(client);
  transportTestHooks(hooks.transport)
    ..remoteVersion = 'SSH-2.0-TestServer'
    ..kexInProgress = false;
  hooks.handleTransportReady();
  // SSH_MSG_USERAUTH_SUCCESS (52).
  hooks.transport.onMessage!(Uint8List.fromList([52]));
  return client;
}

Uint8List _tcpipForwardSuccessPayload(int assignedPort) {
  final writer = SSHMessageWriter()..writeUint32(assignedPort);
  return SSH_Message_Request_Success(writer.takeBytes()).encode();
}

void main() {
  group('SSHClient reverse-forward cancellation', () {
    test('waits for server reply, removes from registry on success, and keeps registry on rejection', () async {
      final socket = _LoopbackTestSshSocket();
      final client = _authenticatedTestClient(socket);
      final hooks = clientTestHooks(client);
      addTearDown(client.close);

      final forwardFuture = client.forwardRemote(host: '127.0.0.1', port: 0);
      await Future<void>.delayed(Duration.zero);
      hooks.transport.onMessage!(_tcpipForwardSuccessPayload(9123));
      final forward = await forwardFuture;
      expect(forward, isNotNull);
      expect(forward!.port, 9123);

      // First cancellation is rejected by the server -> returns false and
      // retains the forward in the client registry so it can be retried.
      final rejectedFuture = forward.cancel(
        timeout: const Duration(seconds: 2),
      );
      await Future<void>.delayed(Duration.zero);
      hooks.transport.onMessage!(SSH_Message_Request_Failure().encode());
      expect(await rejectedFuture, isFalse);

      // Retry cancellation -> server accepts -> returns true and removes from
      // registry; a subsequent cancel sees it is already gone.
      final acceptedFuture = forward.cancel(
        timeout: const Duration(seconds: 2),
      );
      await Future<void>.delayed(Duration.zero);
      hooks.transport.onMessage!(
        SSH_Message_Request_Success(Uint8List(0)).encode(),
      );
      expect(await acceptedFuture, isTrue);
      expect(await forward.cancel(), isFalse);
    });

    test('disconnected transport during cancellation completes cleanly with no unhandled zone errors', () async {
      final zoneErrors = <Object>[];
      await runZonedGuarded(
        () async {
          final socket = _LoopbackTestSshSocket();
          final client = _authenticatedTestClient(socket);
          final hooks = clientTestHooks(client);

          final forwardFuture = client.forwardRemote(
            host: '127.0.0.1',
            port: 8022,
          );
          await Future<void>.delayed(Duration.zero);
          hooks.transport.onMessage!(_tcpipForwardSuccessPayload(8022));
          final forward = (await forwardFuture)!;

          final cancelFuture = forward.cancel(
            timeout: const Duration(seconds: 2),
          );
          await Future<void>.delayed(Duration.zero);

          // Tear down the transport before the server replies.
          hooks.handleTransportClosed(SSHSocketError('transport dropped'));
          await socket.close();

          expect(await cancelFuture, isFalse);
          // Legacy fire-and-forget close() after disconnect must also not leak.
          forward.close();
          await pumpEventQueue();
        },
        (error, _) {
          zoneErrors.add(error);
        },
      );
      expect(zoneErrors, isEmpty);
    });

    test('bounded timeout throws TimeoutException and late transport close leaks no zone error', () async {
      final zoneErrors = <Object>[];
      await runZonedGuarded(
        () async {
          final socket = _LoopbackTestSshSocket();
          final client = _authenticatedTestClient(socket);
          final hooks = clientTestHooks(client);

          final forwardFuture = client.forwardRemote(
            host: '127.0.0.1',
            port: 8022,
          );
          await Future<void>.delayed(Duration.zero);
          hooks.transport.onMessage!(_tcpipForwardSuccessPayload(8022));
          final forward = (await forwardFuture)!;

          await expectLater(
            forward.cancel(timeout: const Duration(milliseconds: 20)),
            throwsA(isA<TimeoutException>()),
          );

          hooks.handleTransportClosed(SSHSocketError('late disconnect'));
          await socket.close();
          await pumpEventQueue();
        },
        (error, _) {
          zoneErrors.add(error);
        },
      );
      expect(zoneErrors, isEmpty);
    });
  });

  group('SshSession.stopForward reverse-forward cancellation', () {
    test('keeps tunnel registered when server rejects cancel-tcpip-forward and removes it when accepted', () async {
      final socket = _LoopbackTestSshSocket();
      final client = _authenticatedTestClient(socket);
      final hooks = clientTestHooks(client);
      final session = SshSession(
        connectionId: 1,
        hostId: 10,
        client: client,
        config: const SshConnectionConfig(
          hostname: 'example.com',
          port: 22,
          username: 'tester',
        ),
      );
      addTearDown(() async {
        hooks.handleTransportClosed(null);
        await session.close();
      });

      final startFuture = session.startRemoteForward(
        portForwardId: 5,
        remoteHost: '127.0.0.1',
        remotePort: 8022,
        localHost: '127.0.0.1',
        localPort: 3000,
      );
      await Future<void>.delayed(Duration.zero);
      hooks.transport.onMessage!(_tcpipForwardSuccessPayload(8022));
      expect(await startFuture, isTrue);
      expect(session.isPortForwardActive(5), isTrue);

      // Server rejects cancellation: stopForward throws and keeps tunnel active.
      final rejectedStop = session.stopForward(5);
      await Future<void>.delayed(Duration.zero);
      hooks.transport.onMessage!(SSH_Message_Request_Failure().encode());
      await expectLater(
        rejectedStop,
        throwsA(isA<SshRemoteForwardCancelException>()),
      );
      expect(session.isPortForwardActive(5), isTrue);

      // Retry when server accepts: tunnel is removed cleanly.
      final acceptedStop = session.stopForward(5);
      await Future<void>.delayed(Duration.zero);
      hooks.transport.onMessage!(
        SSH_Message_Request_Success(Uint8List(0)).encode(),
      );
      await acceptedStop;
      expect(session.isPortForwardActive(5), isFalse);
    });

    test(
      'disconnected transport during stopForward removes tunnel without error',
      () async {
        final zoneErrors = <Object>[];
        await runZonedGuarded(
          () async {
            final socket = _LoopbackTestSshSocket();
            final client = _authenticatedTestClient(socket);
            final hooks = clientTestHooks(client);
            final session = SshSession(
              connectionId: 2,
              hostId: 10,
              client: client,
              config: const SshConnectionConfig(
                hostname: 'example.com',
                port: 22,
                username: 'tester',
              ),
            );
            addTearDown(session.close);

            final startFuture = session.startRemoteForward(
              portForwardId: 6,
              remoteHost: '127.0.0.1',
              remotePort: 8023,
              localHost: '127.0.0.1',
              localPort: 3001,
            );
            await Future<void>.delayed(Duration.zero);
            hooks.transport.onMessage!(_tcpipForwardSuccessPayload(8023));
            expect(await startFuture, isTrue);

            final stopFuture = session.stopForward(6);
            await Future<void>.delayed(Duration.zero);
            hooks.handleTransportClosed(SSHSocketError('network lost'));
            await socket.close();

            await stopFuture;
            expect(session.isPortForwardActive(6), isFalse);
            await pumpEventQueue();
          },
          (error, _) {
            zoneErrors.add(error);
          },
        );
        expect(zoneErrors, isEmpty);
      },
    );
  });
}
