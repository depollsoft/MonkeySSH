// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/controllers/acp_sftp_client_cache.dart';
import 'package:monkeyssh/presentation/screens/terminal/terminal_path_verifier.dart';

import '../../helpers/mocks.dart';
import '../../helpers/one_by_one_sftp_server.dart';

const _uploadBytes = 2 * 1024 * 1024;

/// A terminal that shows a path while something is uploaded to its host.
class _Terminal {
  _Terminal(this.async, {required Duration pace}) {
    final ssh = MockSshClient();
    when(ssh.close).thenAnswer((_) async {});
    when(ssh.sftp).thenAnswer((_) async {
      final server = OneByOneSftpServer(pace: pace);
      servers.add(server);
      return server.client;
    });
    session = SshSession(
      connectionId: 7,
      hostId: 1,
      client: ssh,
      config: const SshConnectionConfig(
        hostname: 'terminal.example.com',
        port: 22,
        username: 'root',
      ),
    );
    verifier = TerminalPathVerifier(
      currentScope: () => '/project',
      workingDirectory: () => '/project',
      activeSession: () => session,
      isMounted: () => mounted,
      onCacheChanged: () {},
      showMessage: (_) {},
      now: () => DateTime(2026).add(async.elapsed),
    );
  }

  final FakeAsync async;
  final servers = <OneByOneSftpServer>[];
  late final SshSession session;
  late final TerminalPathVerifier verifier;
  bool mounted = true;

  /// The end of the upload: null while it runs, otherwise true or the error.
  Object? upload;

  void startUpload() {
    session
        .sftp()
        .then((sftp) => sftp.open('/tmp/picture'))
        .then((file) async {
          await file.writeBytes(Uint8List(_uploadBytes));
          await file.close();
        })
        .then<void>((_) => upload = true, onError: (Object e) => upload = e);
    async.flushMicrotasks();
  }

  /// Shows [path] and waits until its check has given up.
  void showPath(String path) {
    verifier.primeTerminalFilePathVerification(path);
    async.elapse(const Duration(seconds: 5, milliseconds: 100));
  }

  /// The client that others get at this moment.
  SftpClient get shared {
    late SftpClient client;
    session.sftp().then((sftp) => client = sftp);
    async.flushMicrotasks();
    return client;
  }

  void close() {
    mounted = false;
    verifier
      ..cancelPendingBatch()
      ..disposeTerminalPathVerificationSftp();
    session.close();
    // The servers also need a moment to come to an end.
    async.elapse(const Duration(minutes: 5));
    expect(async.pendingTimers, isEmpty);
  }
}

void registerDomainServicesSessionSftpClientTests() {
  group('a check of a path that takes too long', () {
    void withTerminal(
      Duration pace,
      void Function(FakeAsync async, _Terminal terminal) body,
    ) => fakeAsync((async) {
      final terminal = _Terminal(async, pace: pace);
      body(async, terminal);
      terminal.close();
    });

    test('leaves the upload in front of it alone', () {
      withTerminal(const Duration(milliseconds: 500), (async, terminal) {
        terminal
          ..startUpload()
          ..showPath('lib/main.dart');
        expect(terminal.shared, same(terminal.servers.single.client));
        async.elapse(const Duration(minutes: 1));
        expect(terminal.upload, true);
        expect(terminal.servers.single.written, _uploadBytes);
        expect(terminal.servers.single.client.isClosed, isFalse);
      });
    });

    test('gets everyone a new client if the server is stuck', () {
      withTerminal(const Duration(milliseconds: 500), (async, terminal) {
        terminal.startUpload();
        async.elapse(const Duration(seconds: 4));
        terminal.servers.single.hang();
        terminal.showPath('lib/main.dart');
        final stuck = terminal.servers.single.client;
        expect(terminal.shared, isNot(same(stuck)));
        expect(terminal.shared, same(terminal.servers.last.client));

        // Half a minute after its last answer, the upload is given up.
        async.elapse(const Duration(seconds: 24));
        expect(stuck.isClosed, isFalse);
        expect(terminal.upload, isNull);
        async.elapse(const Duration(seconds: 2));
        expect(stuck.isClosed, isTrue);
        expect(terminal.upload, isA<SftpError>());
        expect(terminal.servers, hasLength(2));
      });
    });

    test('lets an upload go on after a pause', () {
      withTerminal(const Duration(milliseconds: 500), (async, terminal) {
        terminal.startUpload();
        async.elapse(const Duration(seconds: 4));
        final first = terminal.servers.single..hang();
        terminal.showPath('lib/main.dart');
        expect(terminal.shared, isNot(same(first.client)));
        async.elapse(const Duration(seconds: 10));
        first.resume();
        async.elapse(const Duration(seconds: 40));
        expect(terminal.upload, true);
        expect(first.written, _uploadBytes);

        // Nobody needs it any more.
        async.elapse(const Duration(seconds: 30));
        expect(first.client.isClosed, isTrue);
        expect(terminal.shared.isClosed, isFalse);
      });
    });

    test('does not hold a time without requests against the server', () {
      withTerminal(const Duration(milliseconds: 10), (async, terminal) {
        final client = terminal.shared;
        async.elapse(const Duration(minutes: 5));
        terminal.servers.single.hang();
        terminal
          ..startUpload()
          ..showPath('lib/main.dart');
        expect(client.isClosed, isFalse);
        terminal.servers.single.resume();
        async.elapse(const Duration(seconds: 10));
        expect(terminal.upload, true);
      });
    });

    test('is forgotten once nobody waits for it any more', () {
      withTerminal(const Duration(milliseconds: 10), (async, terminal) {
        final client = terminal.shared;
        final server = terminal.servers.single..forgetsLookups = true;
        // Something else is answered, so the server is not stuck.
        final others = Timer.periodic(
          const Duration(seconds: 1),
          (_) => client.absolute('.').ignore(),
        );
        terminal.showPath('lib/main.dart');
        async.elapse(const Duration(seconds: 30));
        others.cancel();
        async.elapse(const Duration(minutes: 5));
        expect(terminal.shared, same(client));

        server.hang();
        terminal
          ..startUpload()
          ..showPath('lib/other.dart');
        expect(client.isClosed, isFalse);
        server.resume();
        async.elapse(const Duration(seconds: 10));
        expect(terminal.upload, true);
      });
    });

    test('leaves no work for a client that others gave up', () {
      withTerminal(const Duration(milliseconds: 500), (async, terminal) {
        terminal.showPath('lib/main.dart');
        final stuck = terminal.servers.single..hang();
        expect(stuck.lookups, 1);
        terminal.startUpload();
        async.elapse(const Duration(seconds: 10));
        terminal.session.discardSftpClient(stuck.client, timedOut: true);

        terminal.showPath('lib/other.dart');
        expect(stuck.lookups, 1);
        expect(terminal.servers.last.lookups, 1);
        expect(stuck.client.isClosed, isFalse);
      });
    });

    test('takes no more paths to a client that is given up under it', () {
      withTerminal(const Duration(milliseconds: 500), (async, terminal) {
        terminal.startUpload();
        terminal.verifier.primeTerminalFilePathVerification('lib/main.dart');
        async.elapse(const Duration(seconds: 1));
        final first = terminal.servers.single;
        expect(first.lookups, 1);
        terminal.session.discardSftpClient(first.client);

        terminal.showPath('lib/other.dart');
        async.elapse(const Duration(seconds: 40));
        expect(first.lookups, 1);
        expect(terminal.servers.last.lookups, 1);
        expect(terminal.upload, true);
      });
    });

    test('keeps the paths it had not sent when others gave up first', () {
      withTerminal(const Duration(milliseconds: 500), (async, terminal) {
        final stuck = terminal.shared;
        async.elapse(const Duration(seconds: 1));
        final first = terminal.servers.single..hang();
        terminal.verifier.primeTerminalFilePathVerification('lib/main.dart');
        async.elapse(const Duration(seconds: 1));
        expect(first.lookups, 1);
        terminal.session.discardSftpClient(stuck);

        terminal.verifier.primeTerminalFilePathVerification('lib/other.dart');
        async.elapse(const Duration(minutes: 1));
        expect(terminal.servers, hasLength(2));
        expect(first.lookups, 1);
        expect(terminal.servers.last.lookups, 1);
      });
    });

    test('keeps them also when a tap has opened a new client since', () {
      withTerminal(const Duration(milliseconds: 500), (async, terminal) {
        final stuck = terminal.shared;
        async.elapse(const Duration(seconds: 1));
        final first = terminal.servers.single..hang();
        terminal.verifier.primeTerminalFilePathVerification('lib/main.dart');
        async.elapse(const Duration(seconds: 1));
        terminal.session.discardSftpClient(stuck);

        terminal.verifier
          ..primeTerminalFilePathVerification('lib/other.dart')
          ..resolveVerifiedTerminalFilePath('lib/tapped.dart').ignore();
        async.elapse(const Duration(seconds: 1));
        expect(terminal.servers, hasLength(2));
        expect(terminal.servers.last.lookups, 1);
        async.elapse(const Duration(minutes: 1));
        expect(first.lookups, 1);
        expect(terminal.servers.last.lookups, 2);
      });
    });

    test('does not go to a client that has been closed meanwhile', () {
      withTerminal(const Duration(milliseconds: 500), (async, terminal) {
        terminal.showPath('lib/main.dart');
        final stuck = terminal.servers.single..hang();
        terminal.startUpload();
        async.elapse(const Duration(seconds: 10));
        terminal.session.discardSftpClient(stuck.client, timedOut: true);
        async.elapse(const Duration(minutes: 1));
        expect(stuck.client.isClosed, isTrue);

        terminal.showPath('lib/other.dart');
        expect(terminal.servers, hasLength(2));
        expect(terminal.servers.last.lookups, 1);
      });
    });

    test('gets the chat a new client too', () {
      withTerminal(const Duration(milliseconds: 500), (async, terminal) {
        final chat = AcpSftpClientCache();
        SftpClient? chatClient() {
          SftpClient? client;
          chat
              .ensure(connectionId: 7, open: terminal.session.sftp)
              .then((sftp) => client = sftp);
          async.flushMicrotasks();
          expect(chat.clientForConnection(7), same(client));
          return client;
        }

        final stuck = chatClient();
        terminal.startUpload();
        async.elapse(const Duration(seconds: 4));
        expect(chatClient(), same(stuck));
        terminal.servers.single.hang();
        terminal.showPath('lib/main.dart');
        expect(chat.clientForConnection(7), isNull);
        final second = chatClient();
        expect(second, isNot(same(stuck)));
        expect(second, same(terminal.shared));

        // As when the server ends the channel.
        second!.close();
        expect(chat.clientForConnection(7), isNull);
        expect(chatClient(), isNot(same(second)));
        expect(terminal.servers, hasLength(3));
      });
    });

    test('sees that half an answer is an answer', () {
      withTerminal(const Duration(milliseconds: 10), (async, terminal) {
        final client = terminal.shared;
        terminal.servers.single.timePerByte = const Duration(seconds: 1);
        SftpFileAttrs? answer;
        client.stat('/tmp').then((attrs) => answer = attrs);
        async.elapse(const Duration(milliseconds: 10500));
        expect(answer, isNull);
        expect(
          SftpClient.silenceOf(client),
          lessThan(const Duration(seconds: 1)),
        );
        async.elapse(const Duration(seconds: 20));
        expect(answer, isNotNull);
      });
    });

    test('is not the only reason to replace a client', () {
      withTerminal(const Duration(milliseconds: 500), (async, terminal) {
        terminal.startUpload();
        async.elapse(const Duration(seconds: 4));
        final first = terminal.servers.single;
        // Such as after a reply that makes no sense.
        terminal.session.discardSftpClient(first.client);
        expect(terminal.shared, isNot(same(first.client)));
        async.elapse(const Duration(seconds: 40));
        expect(terminal.upload, true);
      });
    });

    test('leaves nothing open behind the connection', () {
      withTerminal(const Duration(milliseconds: 500), (async, terminal) {
        terminal.startUpload();
        async.elapse(const Duration(seconds: 4));
        terminal.servers.single.hang();
        terminal
          ..showPath('lib/main.dart')
          ..shared
          ..close();
        expect(terminal.servers, hasLength(2));
        for (final server in terminal.servers) {
          expect(server.client.isClosed, isTrue);
        }
      });
    });
  });
}
