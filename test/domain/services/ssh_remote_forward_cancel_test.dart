// ignore_for_file: implementation_imports

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:dartssh2/src/forward/socket_tunnel_io.dart';
import 'package:dartssh2/src/message/msg_channel.dart';
import 'package:dartssh2/src/message/msg_request.dart';
import 'package:dartssh2/src/ssh_channel.dart';
import 'package:dartssh2/src/ssh_client.dart' show clientTestHooks;
import 'package:dartssh2/src/ssh_message.dart';
import 'package:dartssh2/src/ssh_transport.dart' show transportTestHooks;
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';

import '../../helpers/uncaught_errors.dart';

class _FailingDoneSocket extends Stream<Uint8List> implements Socket {
  _FailingDoneSocket({required this.doneError});

  final Object doneError;
  final _input = StreamController<Uint8List>();
  final _done = Completer<void>();

  void triggerDoneError() {
    if (!_done.isCompleted) {
      _done.completeError(doneError);
    }
  }

  void finishInput() {
    if (!_input.isClosed) {
      unawaited(_input.close());
    }
  }

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _input.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    triggerDoneError();
    throw const SocketException('Connection reset by peer');
  }

  @override
  Future<void> get done => _done.future;

  @override
  Future<void> close() async {
    finishInput();
  }

  @override
  void destroy() {
    finishInput();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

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

class _FastTimeoutSshSession extends SshSession {
  _FastTimeoutSshSession({
    required super.connectionId,
    required super.hostId,
    required super.client,
    required super.config,
    this.startTimeout = const Duration(milliseconds: 20),
  });

  final Duration startTimeout;

  @override
  Duration get portForwardStartTimeout => startTimeout;

  @override
  Duration get remoteForwardCancelTimeout => const Duration(milliseconds: 20);
}

List<int> _outboundMessageIds(_LoopbackTestSshSocket socket, {int from = 0}) =>
    [
      for (final chunk in socket.sentChunks.skip(from))
        if (chunk.length > 5) chunk[5],
    ];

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
      // registry; a subsequent cancel is idempotent (returns true without
      // sending another global request).
      final acceptedFuture = forward.cancel(
        timeout: const Duration(seconds: 2),
      );
      await Future<void>.delayed(Duration.zero);
      hooks.transport.onMessage!(
        SSH_Message_Request_Success(Uint8List(0)).encode(),
      );
      expect(await acceptedFuture, isTrue);
      final chunksBeforeRepeat = socket.sentChunks.length;
      expect(await forward.cancel(), isTrue);
      expect(socket.sentChunks.length, chunksBeforeRepeat);
    });

    test('disconnected transport during cancellation completes cleanly with no unhandled zone errors', () async {
      final zoneErrors = await collectUncaughtErrors(() async {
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
      });
      expect(zoneErrors, isEmpty);
    });

    test('bounded timeout throws TimeoutException and late transport close leaks no zone error', () async {
      final zoneErrors = await collectUncaughtErrors(() async {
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
      });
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
        final zoneErrors = await collectUncaughtErrors(() async {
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
        });
        expect(zoneErrors, isEmpty);
      },
    );

    test('reconciles tunnel registry on late server acceptance after timeout and allows retry/restart', () async {
      final socket = _LoopbackTestSshSocket();
      final client = _authenticatedTestClient(socket);
      final hooks = clientTestHooks(client);
      final session = _FastTimeoutSshSession(
        connectionId: 3,
        hostId: 10,
        client: client,
        config: const SshConnectionConfig(
          hostname: 'example.com',
          port: 22,
          username: 'tester',
        ),
        startTimeout: const Duration(seconds: 2),
      );
      addTearDown(() async {
        hooks.handleTransportClosed(null);
        await session.close();
      });

      final startFuture = session.startRemoteForward(
        portForwardId: 7,
        remoteHost: '127.0.0.1',
        remotePort: 8024,
        localHost: '127.0.0.1',
        localPort: 3002,
      );
      await Future<void>.delayed(Duration.zero);
      hooks.transport.onMessage!(_tcpipForwardSuccessPayload(8024));
      expect(await startFuture, isTrue);
      expect(session.isPortForwardActive(7), isTrue);

      // Stop times out while server is slow; tunnel stays registered.
      await expectLater(
        session.stopForward(7),
        throwsA(isA<TimeoutException>()),
      );
      expect(session.isPortForwardActive(7), isTrue);

      // Server later accepts the in-flight cancel-tcpip-forward request.
      final chunksBeforeAccept = socket.sentChunks.length;
      hooks.transport.onMessage!(
        SSH_Message_Request_Success(Uint8List(0)).encode(),
      );
      await pumpEventQueue();

      // Registry is reconciled automatically without disconnecting SSH.
      expect(session.isPortForwardActive(7), isFalse);
      expect(socket.sentChunks.length, chunksBeforeAccept);

      // Retrying Stop succeeds cleanly instead of throwing rejection.
      await session.stopForward(7);
      expect(session.isPortForwardActive(7), isFalse);

      // Restarting the same forward ID works on the existing SSH client.
      final restartFuture = session.startRemoteForward(
        portForwardId: 7,
        remoteHost: '127.0.0.1',
        remotePort: 8024,
        localHost: '127.0.0.1',
        localPort: 3002,
      );
      await Future<void>.delayed(Duration.zero);
      hooks.transport.onMessage!(_tcpipForwardSuccessPayload(8024));
      expect(await restartFuture, isTrue);
      expect(session.isPortForwardActive(7), isTrue);
    });

    test('retrying stopForward immediately after late server acceptance succeeds without rejection', () async {
      final socket = _LoopbackTestSshSocket();
      final client = _authenticatedTestClient(socket);
      final hooks = clientTestHooks(client);
      final session = _FastTimeoutSshSession(
        connectionId: 4,
        hostId: 10,
        client: client,
        config: const SshConnectionConfig(
          hostname: 'example.com',
          port: 22,
          username: 'tester',
        ),
        startTimeout: const Duration(seconds: 2),
      );
      addTearDown(() async {
        hooks.handleTransportClosed(null);
        await session.close();
      });

      final startFuture = session.startRemoteForward(
        portForwardId: 8,
        remoteHost: '127.0.0.1',
        remotePort: 8025,
        localHost: '127.0.0.1',
        localPort: 3003,
      );
      await Future<void>.delayed(Duration.zero);
      hooks.transport.onMessage!(_tcpipForwardSuccessPayload(8025));
      expect(await startFuture, isTrue);

      await expectLater(
        session.stopForward(8),
        throwsA(isA<TimeoutException>()),
      );

      // Server accepts and user immediately retries stopForward in the same
      // turn before background reconciliation finishes.
      hooks.transport.onMessage!(
        SSH_Message_Request_Success(Uint8List(0)).encode(),
      );
      await session.stopForward(8);
      expect(session.isPortForwardActive(8), isFalse);
    });

    test('late abandoned remote forward closes local stream even when cancel is rejected or times out', () async {
      for (final rejectCancel in [true, false]) {
        final zoneErrors = await collectUncaughtErrors(() async {
          final socket = _LoopbackTestSshSocket();
          final client = _authenticatedTestClient(socket);
          final hooks = clientTestHooks(client);
          final session = _FastTimeoutSshSession(
            connectionId: rejectCancel ? 5 : 6,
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

          final port = rejectCancel ? 8026 : 8027;
          // startRemoteForward times out and schedules _closeLateRemoteForward.
          expect(
            await session.startRemoteForward(
              portForwardId: 9,
              remoteHost: '127.0.0.1',
              remotePort: port,
              localHost: '127.0.0.1',
              localPort: 3004,
            ),
            isFalse,
          );
          expect(session.isPortForwardActive(9), isFalse);

          // Server replies late to tcpip-forward, triggering best-effort cancel.
          hooks.transport.onMessage!(_tcpipForwardSuccessPayload(port));
          await Future<void>.delayed(Duration.zero);

          if (rejectCancel) {
            // Server rejects cancel-tcpip-forward.
            hooks.transport.onMessage!(SSH_Message_Request_Failure().encode());
            await pumpEventQueue();
          } else {
            // Server never replies to cancel-tcpip-forward -> timeout.
            await Future<void>.delayed(const Duration(milliseconds: 40));
            await pumpEventQueue();
          }

          // Incoming forwarded-tcpip channel must be rejected locally with
          // SSH_Message_Channel_Open_Failure rather than accepted/buffered.
          final chunksBeforeOpen = socket.sentChunks.length;
          hooks.transport.onMessage!(
            SSH_Message_Channel_Open.forwardedTcpip(
              senderChannel: 42,
              initialWindowSize: 65536,
              maximumPacketSize: 32768,
              host: '127.0.0.1',
              port: port,
              originatorIP: '127.0.0.1',
              originatorPort: 54321,
            ).encode(),
          );
          await pumpEventQueue();

          final replyIds = _outboundMessageIds(socket, from: chunksBeforeOpen);
          expect(
            replyIds,
            contains(SSH_Message_Channel_Open_Failure.messageId),
          );
          expect(
            replyIds,
            isNot(contains(SSH_Message_Channel_Confirmation.messageId)),
          );
        });
        expect(zoneErrors, isEmpty);
      }
    });
  });

  group('SSHClient.forwardRemotePort cancellation and socket errors', () {
    test('propagates rejected cancellation, refuses incoming channels, and retries on next close', () async {
      final socket = _LoopbackTestSshSocket();
      final client = _authenticatedTestClient(socket);
      final hooks = clientTestHooks(client);
      addTearDown(client.close);

      final target = await ServerSocket.bind('127.0.0.1', 0);
      var acceptedCount = 0;
      final targetSub = target.listen((incoming) {
        acceptedCount++;
        incoming.destroy();
      });
      addTearDown(() async {
        await targetSub.cancel();
        await target.close();
      });

      final starting = client.forwardRemotePort(
        '127.0.0.1',
        target.port,
        bindHost: '127.0.0.1',
        bindPort: 0,
      );
      await Future<void>.delayed(Duration.zero);
      hooks.transport.onMessage!(_tcpipForwardSuccessPayload(9456));
      final portForward = await starting;
      expect(portForward.port, 9456);

      var doneCompleted = false;
      unawaited(portForward.done.then((_) => doneCompleted = true));

      // First close attempt is rejected by the server.
      final firstClose = portForward.close();
      await Future<void>.delayed(Duration.zero);
      hooks.transport.onMessage!(SSH_Message_Request_Failure().encode());
      await expectLater(firstClose, throwsA(isA<SSHForwardError>()));
      await pumpEventQueue();
      expect(portForward.isClosed, isTrue);
      expect(doneCompleted, isFalse);

      // Incoming forwarded-tcpip channel while server still listens must be
      // rejected at the SSH layer and never dialed to the local target.
      final chunksBeforeOpen = socket.sentChunks.length;
      hooks.transport.onMessage!(
        SSH_Message_Channel_Open.forwardedTcpip(
          senderChannel: 77,
          initialWindowSize: 65536,
          maximumPacketSize: 32768,
          host: '127.0.0.1',
          port: 9456,
          originatorIP: '127.0.0.1',
          originatorPort: 50001,
        ).encode(),
      );
      await pumpEventQueue();
      final replyIds = _outboundMessageIds(socket, from: chunksBeforeOpen);
      expect(replyIds, contains(SSH_Message_Channel_Open_Failure.messageId));
      expect(
        replyIds,
        isNot(contains(SSH_Message_Channel_Confirmation.messageId)),
      );
      expect(acceptedCount, 0);

      // Second close retries cancel-tcpip-forward and completes done on success.
      final secondClose = portForward.close();
      await Future<void>.delayed(Duration.zero);
      hooks.transport.onMessage!(
        SSH_Message_Request_Success(Uint8List(0)).encode(),
      );
      await secondClose;
      await portForward.done.timeout(const Duration(seconds: 2));
      expect(doneCompleted, isTrue);
    });

    test(
      'completes done when the SSH connection ends after a rejected cancel',
      () async {
        final socket = _LoopbackTestSshSocket();
        final client = _authenticatedTestClient(socket);
        final hooks = clientTestHooks(client);
        addTearDown(client.close);

        final starting = client.forwardRemotePort(
          '127.0.0.1',
          9,
          bindHost: '127.0.0.1',
          bindPort: 0,
        );
        await Future<void>.delayed(Duration.zero);
        hooks.transport.onMessage!(_tcpipForwardSuccessPayload(9457));
        final portForward = await starting;

        final firstClose = portForward.close();
        await Future<void>.delayed(Duration.zero);
        hooks.transport.onMessage!(SSH_Message_Request_Failure().encode());
        await expectLater(firstClose, throwsA(isA<SSHForwardError>()));

        hooks.handleTransportClosed(null);
        await portForward.done.timeout(const Duration(seconds: 2));
      },
    );

    test('joinSocket consumes socket.done errors on peer reset without uncaught async errors', () async {
      final zoneErrors = await collectUncaughtErrors(() async {
        final fakeSocket = _FailingDoneSocket(
          doneError: const SocketException('Broken pipe'),
        );
        final controller = SSHChannelController(
          localId: 1,
          localInitialWindowSize: 65536,
          localMaximumPacketSize: 32768,
          remoteId: 2,
          remoteInitialWindowSize: 65536,
          remoteMaximumPacketSize: 32768,
          sendMessage: (_) {},
        );
        final channel = SSHForwardChannel(controller.channel);
        // Finish the socket input stream right after addStream rejects so
        // channel.sink.addStream completes and joinSocket finishes cleanly.
        unawaited(Future<void>.delayed(Duration.zero, fakeSocket.finishInput));
        await joinSocket(fakeSocket, channel);
        channel.destroy();
        await pumpEventQueue();
      });
      expect(zoneErrors, isEmpty);
    });
  });
}
