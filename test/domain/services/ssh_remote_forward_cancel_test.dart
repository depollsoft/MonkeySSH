// ignore_for_file: implementation_imports

import 'dart:async';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:dartssh2/src/message/msg_channel.dart';
import 'package:dartssh2/src/message/msg_request.dart';
import 'package:dartssh2/src/ssh_client.dart' show clientTestHooks;
import 'package:dartssh2/src/ssh_message.dart';
import 'package:dartssh2/src/ssh_transport.dart' show transportTestHooks;
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';

import '../../helpers/test_fixtures.dart';
import '../../helpers/unhandled_errors.dart';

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
  _FastTimeoutSshSession({required super.client, required this.startTimeout})
    : super(
        connectionId: 1,
        hostId: 10,
        config: const SshConnectionConfig(
          hostname: 'example.com',
          port: 22,
          username: 'tester',
        ),
      );

  final Duration startTimeout;

  @override
  Duration get portForwardStartTimeout => startTimeout;

  @override
  Duration get remoteForwardCancelTimeout => const Duration(milliseconds: 20);
}

/// The server of a loopback connection, whose replies the test sends.
class _FakeServer {
  final socket = _LoopbackTestSshSocket();
  late final client = _authenticatedTestClient(socket);
  late final hooks = clientTestHooks(client);

  /// Accepts the oldest open request. A new forward listens on [port].
  void accept([int? port]) => hooks.transport.onMessage!(
    port == null
        ? SSH_Message_Request_Success(Uint8List(0)).encode()
        : _tcpipForwardSuccessPayload(port),
  );

  /// Rejects the oldest open request.
  void reject() =>
      hooks.transport.onMessage!(SSH_Message_Request_Failure().encode());

  Future<SSHRemoteForward> forwardRemote(int port) async {
    final forward = client.forwardRemote(host: '127.0.0.1', port: port);
    await Future<void>.delayed(Duration.zero);
    accept(port);
    return (await forward)!;
  }

  /// Opens a session, whose cancellations also time out within milliseconds
  /// when [startTimeout] is set.
  SshSession openSession({Duration? startTimeout}) {
    final session = startTimeout == null
        ? testSshSession(client, hostId: 10)
        : _FastTimeoutSshSession(client: client, startTimeout: startTimeout);
    addTearDown(() async {
      hooks.handleTransportClosed(null);
      await session.close();
    });
    return session;
  }

  Future<void> startForward(SshSession session, int id, int port) async {
    final started = session.startRemoteForward(
      portForwardId: id,
      remoteHost: '127.0.0.1',
      remotePort: port,
      localHost: '127.0.0.1',
      localPort: 3000,
    );
    await Future<void>.delayed(Duration.zero);
    accept(port);
    expect(await started, isTrue);
  }
}

List<int> _outboundMessageIds(_LoopbackTestSshSocket socket, {int from = 0}) =>
    [
      for (final chunk in socket.sentChunks.skip(from))
        if (chunk.length > 5) chunk[5],
    ];

void main() {
  group('SSHClient reverse-forward cancellation', () {
    test('waits for server reply, removes from registry on success, and keeps registry on rejection', () async {
      final server = _FakeServer();
      addTearDown(server.client.close);

      final forwardFuture = server.client.forwardRemote(
        host: '127.0.0.1',
        port: 0,
      );
      await Future<void>.delayed(Duration.zero);
      server.accept(9123);
      final forward = await forwardFuture;
      expect(forward, isNotNull);
      expect(forward!.port, 9123);

      // First cancellation is rejected by the server -> returns false and
      // retains the forward in the client registry so it can be retried.
      final rejectedFuture = forward.cancel(
        timeout: const Duration(seconds: 2),
      );
      await Future<void>.delayed(Duration.zero);
      server.reject();
      expect(await rejectedFuture, isFalse);

      // Retry cancellation -> server accepts -> returns true and removes from
      // registry; a subsequent cancel is idempotent (returns true without
      // sending another global request).
      final acceptedFuture = forward.cancel(
        timeout: const Duration(seconds: 2),
      );
      await Future<void>.delayed(Duration.zero);
      server.accept();
      expect(await acceptedFuture, isTrue);
      final chunksBeforeRepeat = server.socket.sentChunks.length;
      expect(await forward.cancel(), isTrue);
      expect(server.socket.sentChunks.length, chunksBeforeRepeat);
    });

    test('disconnected transport during cancellation completes cleanly with no unhandled zone errors', () async {
      await expectNoUnhandledErrors(() async {
        final server = _FakeServer();
        final forward = await server.forwardRemote(8022);

        final cancelFuture = forward.cancel(
          timeout: const Duration(seconds: 2),
        );
        await Future<void>.delayed(Duration.zero);

        // Tear down the transport before the server replies.
        server.hooks.handleTransportClosed(SSHSocketError('transport dropped'));
        await server.socket.close();

        expect(await cancelFuture, isFalse);
        // Legacy fire-and-forget close() after disconnect must also not leak.
        forward.close();
        await pumpEventQueue();
      });
    });

    test('bounded timeout throws TimeoutException and late transport close leaks no zone error', () async {
      await expectNoUnhandledErrors(() async {
        final server = _FakeServer();
        final forward = await server.forwardRemote(8022);

        await expectLater(
          forward.cancel(timeout: const Duration(milliseconds: 20)),
          throwsA(isA<TimeoutException>()),
        );

        server.hooks.handleTransportClosed(SSHSocketError('late disconnect'));
        await server.socket.close();
        await pumpEventQueue();
      });
    });
  });

  group('SshSession.stopForward reverse-forward cancellation', () {
    test('keeps tunnel registered when server rejects cancel-tcpip-forward and removes it when accepted', () async {
      final server = _FakeServer();
      final session = server.openSession();

      await server.startForward(session, 5, 8022);
      expect(session.isPortForwardActive(5), isTrue);

      // Server rejects cancellation: stopForward throws and keeps tunnel active.
      final rejectedStop = session.stopForward(5);
      await Future<void>.delayed(Duration.zero);
      server.reject();
      await expectLater(
        rejectedStop,
        throwsA(isA<SshRemoteForwardCancelException>()),
      );
      expect(session.isPortForwardActive(5), isTrue);

      // Retry when server accepts: tunnel is removed cleanly.
      final acceptedStop = session.stopForward(5);
      await Future<void>.delayed(Duration.zero);
      server.accept();
      await acceptedStop;
      expect(session.isPortForwardActive(5), isFalse);
    });

    test(
      'disconnected transport during stopForward removes tunnel without error',
      () async {
        await expectNoUnhandledErrors(() async {
          final server = _FakeServer();
          final session = server.openSession();

          await server.startForward(session, 6, 8023);

          final stopFuture = session.stopForward(6);
          await Future<void>.delayed(Duration.zero);
          server.hooks.handleTransportClosed(SSHSocketError('network lost'));
          await server.socket.close();

          await stopFuture;
          expect(session.isPortForwardActive(6), isFalse);
          await pumpEventQueue();
        });
      },
    );

    test('reconciles tunnel registry on late server acceptance after timeout and allows retry/restart', () async {
      final server = _FakeServer();
      final session = server.openSession(
        startTimeout: const Duration(seconds: 2),
      );

      await server.startForward(session, 7, 8024);
      expect(session.isPortForwardActive(7), isTrue);

      // Stop times out while server is slow; tunnel stays registered.
      await expectLater(
        session.stopForward(7),
        throwsA(isA<TimeoutException>()),
      );
      expect(session.isPortForwardActive(7), isTrue);

      // Server later accepts the in-flight cancel-tcpip-forward request.
      final chunksBeforeAccept = server.socket.sentChunks.length;
      server.accept();
      await pumpEventQueue();

      // Registry is reconciled automatically without disconnecting SSH.
      expect(session.isPortForwardActive(7), isFalse);
      expect(server.socket.sentChunks.length, chunksBeforeAccept);

      // Retrying Stop succeeds cleanly instead of throwing rejection.
      await session.stopForward(7);
      expect(session.isPortForwardActive(7), isFalse);

      // Restarting the same forward ID works on the existing SSH client.
      await server.startForward(session, 7, 8024);
      expect(session.isPortForwardActive(7), isTrue);
    });

    test('retrying stopForward immediately after late server acceptance succeeds without rejection', () async {
      final server = _FakeServer();
      final session = server.openSession(
        startTimeout: const Duration(seconds: 2),
      );

      await server.startForward(session, 8, 8025);

      await expectLater(
        session.stopForward(8),
        throwsA(isA<TimeoutException>()),
      );

      // Server accepts and user immediately retries stopForward in the same
      // turn before background reconciliation finishes.
      server.accept();
      await session.stopForward(8);
      expect(session.isPortForwardActive(8), isFalse);
    });

    test('late abandoned remote forward closes local stream even when cancel is rejected or times out', () async {
      for (final rejectCancel in [true, false]) {
        await expectNoUnhandledErrors(() async {
          final server = _FakeServer();
          final session = server.openSession(
            startTimeout: const Duration(milliseconds: 20),
          );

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
          server.accept(port);
          await Future<void>.delayed(Duration.zero);

          if (rejectCancel) {
            // Server rejects cancel-tcpip-forward.
            server.reject();
            await pumpEventQueue();
          } else {
            // Server never replies to cancel-tcpip-forward -> timeout.
            await Future<void>.delayed(const Duration(milliseconds: 40));
            await pumpEventQueue();
          }

          // Incoming forwarded-tcpip channel must be rejected locally with
          // SSH_Message_Channel_Open_Failure rather than accepted/buffered.
          final chunksBeforeOpen = server.socket.sentChunks.length;
          server.hooks.transport.onMessage!(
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

          final replyIds = _outboundMessageIds(
            server.socket,
            from: chunksBeforeOpen,
          );
          expect(
            replyIds,
            contains(SSH_Message_Channel_Open_Failure.messageId),
          );
          expect(
            replyIds,
            isNot(contains(SSH_Message_Channel_Confirmation.messageId)),
          );
        });
      }
    });
  });
}
