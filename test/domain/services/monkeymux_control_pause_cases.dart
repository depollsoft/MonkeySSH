// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/services/monkeymux_installer_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_service.dart';
import 'package:monkeyssh/domain/services/ssh_exec_queue.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';

import '../../helpers/mock_ssh_exec_session.dart';
import '../../helpers/mocks.dart';

class _Installer extends Mock implements MonkeyMuxInstallerService {}

class _ByteSink extends Mock implements StreamSink<Uint8List> {}

const _seconds = Duration(seconds: 1);

/// Window lists are kept by connection for the whole process.
var _connections = 95100;

/// A host behind a link that can stand still. Whatever is on its way then
/// arrives, in order, once the link works again.
class _Host {
  _Host({this.answersPings = true, this.installs = true}) {
    registerFallbackValue(Uint8List(0));
    async.run((_) => _start());
  }

  void _start() {
    final installer = _Installer();
    when(() => client.isClosed).thenAnswer((_) => lost);
    when(() => client.answersPings).thenAnswer((_) => answersPings);
    when(client.learnAnswersPings).thenAnswer((_) => learned++);
    when(client.ping).thenAnswer((_) {
      final answer = Completer<void>();
      pings.add(async.elapsed);
      _over(() => _over(answer.complete));
      return answer.future;
    });
    when(() => client.execute(any(), pty: any(named: 'pty')))
        .thenAnswer((_) => _open());
    when(() => installer.ensureInstalled(session)).thenAnswer(
      (_) async => installs
          ? const MonkeyMuxInstallation(
              executablePath: '/home/tester/.monkeyssh/bin/monkeymux',
              platform: 'linux-amd64',
              version: '0.1.368',
            )
          : await Completer<MonkeyMuxInstallation>().future,
    );
    service = MonkeyMuxService(
      installer: installer,
      agentSessionMetadataPeriodicRefreshInterval: Duration.zero,
    );
    service.watchWindowChanges(session, 'work').listen((_) {});
  }

  final async = FakeAsync();
  final client = MockSshClient();
  late final session =
      SshSession(
          connectionId: _connections++,
          hostId: 1,
          client: client,
          config: const SshConnectionConfig(
            hostname: 'example.com',
            port: 22,
            username: 'tester',
          ),
        )
        ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
        ..remoteMuxSessionName = 'work';
  late final MonkeyMuxService service;

  /// How long everything needs from one end to the other.
  final delay = const Duration(milliseconds: 100);

  /// Whether the server answers pings, and is known to.
  bool answersPings;

  /// Whether the helper is found on the host, or looked for without an end.
  final bool installs;

  /// Whether the helper reads what it gets but never answers.
  bool hangs = false;

  /// How long the helper needs for an answer.
  Duration work = Duration.zero;

  /// Whether the connection is over.
  bool lost = false;

  int learned = 0;
  final pings = <Duration>[];

  /// What the helper got, over all its channels.
  final done = <Map<String, Object?>>[];
  final channels = <({SSHSession session, Completer<void> ended})>[];
  var _still = false;
  final _held = <void Function()>[];

  Iterable<Object?> get doneTypes => done.map((request) => request['type']);

  void _over(void Function() arrive) =>
      _after(delay, () => _still ? _held.add(arrive) : arrive());

  void _after(Duration time, void Function() run) =>
      async.run((_) => Timer(time, run));

  void standStill() => _still = true;

  void goOn() {
    _still = false;
    final held = [..._held];
    _held.clear();
    async.run((_) {
      for (final arrive in held) {
        arrive();
      }
    });
  }

  Future<SSHSession> _open() async {
    // ignore: close_sinks, lives as long as the test
    final output = StreamController<Uint8List>();
    final channel = MockSessionWithChannel();
    final stdin = _ByteSink();
    final ended = Completer<void>();
    void say(Map<String, Object?> message) {
      if (ended.isCompleted) return;
      output.add(Uint8List.fromList(utf8.encode('${jsonEncode(message)}\n')));
    }

    when(stdin.close).thenAnswer((_) async {});
    when(() => channel.stdin).thenReturn(stdin);
    when(() => channel.stdout).thenAnswer((_) => output.stream);
    when(() => channel.stderr).thenAnswer((_) => const Stream.empty());
    when(() => channel.done).thenAnswer((_) => ended.future);
    when(channel.close).thenAnswer((_) {
      if (!ended.isCompleted) ended.complete();
    });
    when(() => channel.write(any())).thenAnswer((invocation) {
      final request = jsonDecode(
        utf8.decode(invocation.positionalArguments.single as Uint8List),
      ) as Map<String, Object?>;
      _over(() {
        done.add(request);
        if (hangs) return;
        _after(work, () => _over(() => say(_answer(request))));
      });
    });
    channels.add((session: channel, ended: ended));
    say({
      'type': 'hello',
      'status': 'ok',
      'version': '0.1.368',
      'capabilities': ['acp-stream-v1'],
    });
    _say = say;
    return channel;
  }

  late void Function(Map<String, Object?>) _say;

  /// Something the helper sends without being asked.
  void send(Map<String, Object?> message) => _over(() => _say(message));

  Map<String, Object?> _answer(Map<String, Object?> request) =>
      switch (request) {
        {'type': 'close_window' || 'kill_window'} => {
          'id': request['id'],
          'type': 'error',
          'status': 'error',
          'error': 'window "@3" not found',
        },
        {'type': 'list_windows'} => {
          'id': request['id'],
          'type': 'window_list',
          'status': 'ok',
          'windows': <Object>[],
        },
        _ => {'id': request['id'], 'type': 'ok', 'status': 'ok'},
      };

  _Try attempt(Future<Object?> Function() run) {
    final result = _Try();
    async.run((_) {
      run().then<void>(
        (_) => result.at = async.elapsed,
        onError: (Object error) => result
          ..at = async.elapsed
          ..error = error,
      );
      async.flushMicrotasks();
    });
    return result;
  }

  /// Lets [time] go by. What follows a future that was already complete runs
  /// outside the fake clock, so it gets a turn as well.
  Future<void> pass(Duration time) async {
    async.elapse(time);
    for (var turn = 0; turn < 5; turn++) {
      await Future<void>.delayed(Duration.zero);
      async.flushMicrotasks();
    }
  }

  Future<void> close() {
    attempt(() => service.clearCache(session.connectionId));
    return pass(_seconds);
  }

  _Try tap() => attempt(() => service.selectWindow(session, 'work', 1));
}

class _Try {
  Duration? at;
  Object? error;

  bool get worked => at != null && error == null;
}

void registerDomainServicesMonkeymuxControlPauseTests() {
  /// Runs [body] with a host whose control channel is open and at rest.
  void withHost(
    String name,
    Future<void> Function(_Host host) body, {
    bool answersPings = true,
  }) => test(name, () async {
    final host = _Host(answersPings: answersPings);
    final ready = host.tap();
    await host.pass(_seconds);
    expect(ready.worked, isTrue);
    host.done.clear();
    await body(host);
    await host.close();
  });

  group('MonkeyMux commands while the link stands still', () {
    withHost('are answered once it goes on, and sent once', (host) async {
      host.standStill();
      final tap = host.tap();
      final create = host.attempt(
        () => host.service.createWindow(host.session, 'work'),
      );
      final paste = host.attempt(
        () => host.service.injectInput(host.session, 'work', '/tmp/a.png '),
      );
      await host.pass(_seconds * 30);
      expect([tap.at, create.at, paste.at], [null, null, null]);

      host.goOn();
      await host.pass(_seconds);
      expect([tap.worked, create.worked, paste.worked], [true, true, true]);
      expect(host.doneTypes, [
        'select_window',
        'create_window',
        'inject_input',
      ]);
      expect(host.channels, hasLength(1));
      verifyNever(host.channels.single.session.close);
    });

    withHost('leave the chats on their channel alone', (host) async {
      final output = StringBuffer();
      var ended = false;
      late MonkeyMuxAcpStream chat;
      host.attempt(() async {
        final stream = await host.service.openAcpStream(host.session, 'a' * 32);
        chat = stream!;
        return chat.output.listen(
          (bytes) => output.write(utf8.decode(bytes)),
          onDone: () => ended = true,
        );
      });
      await host.pass(_seconds);
      host
        ..done.clear()
        ..standStill();
      final tap = host.tap();
      chat.write(utf8.encode('{"prompt":1}\n'));
      host.send({
        'type': 'acp_stream_data',
        'data': 'a reply',
        'stream': 'a1',
        'bytes': 7,
      });
      await host.pass(_seconds * 15);
      host.goOn();
      await host.pass(_seconds);

      expect(tap.worked, isTrue);
      expect(ended, isFalse);
      expect('$output', 'a reply');
      expect(host.doneTypes, ['select_window', 'acp_stream_write']);
      expect(host.channels, hasLength(1));
    });

    withHost('keep the channel for a heartbeat too', (host) async {
      host.standStill();
      final beat = host.attempt(
        () => host.service.runPushControl(host.session, 'work', {
          'type': 'push_presence',
        }, priority: SshExecPriority.low),
      );
      await host.pass(_seconds * 15);
      host.goOn();
      await host.pass(_seconds);
      expect(beat.worked, isTrue);
      expect(host.channels, hasLength(1));
      verifyNever(host.channels.single.session.close);
    });

    withHost('keep the channel while a window list waits too', (host) async {
      host.standStill();
      final start = host.async.elapsed;
      _Try list() =>
          host.attempt(() => host.service.listWindows(host.session, 'work'));
      final first = list();
      final tap = host.tap();
      await host.pass(_seconds * 29);
      expect([first.at, tap.at], [null, null]);
      // The list has a limit of its own, which leaves the channel alone.
      await host.pass(_seconds);
      expect(first.at! - start, _seconds * 30);
      expect(first.error, isA<TimeoutException>());
      expect(tap.at, isNull);

      final second = list();
      await host.pass(_seconds * 5);
      host.goOn();
      await host.pass(_seconds);
      expect([second.worked, tap.worked], [true, true]);
      expect(host.channels, hasLength(1));
      verifyNever(host.channels.single.session.close);
    });

    withHost('report what the server says about a window that is gone', (
      host,
    ) async {
      host.standStill();
      final close = host.attempt(
        () => host.service.killWindow(host.session, 'work', 3, windowId: '@3'),
      );
      await host.pass(_seconds * 15);
      expect(close.at, isNull);
      host.goOn();
      await host.pass(_seconds);
      expect('${close.error}', contains('window "@3" not found'));
      expect(host.done, hasLength(1));
      verifyNever(host.channels.single.session.close);
    });

    withHost('end with their channel, and are not sent again', (host) async {
      host.standStill();
      final start = host.async.elapsed;
      final tap = host.tap();
      await host.pass(_seconds * 25);
      expect(tap.at, isNull);
      host.channels.single.ended.complete();
      await host.pass(Duration.zero);
      expect(tap.at! - start, _seconds * 25);
      expect('${tap.error}', contains('control channel closed'));
      host.goOn();
      await host.pass(_seconds * 60);
      expect(host.channels, hasLength(2));
      expect(host.doneTypes, ['select_window']);
    });

    withHost('give up in the end if the connection does not', (host) async {
      host.standStill();
      final start = host.async.elapsed;
      final tap = host.tap();
      final second = host.tap();
      await host.pass(_seconds * 54);
      expect([tap.at, second.at], [null, null]);
      await host.pass(_seconds);
      expect(tap.at! - start, _seconds * 55);
      expect(tap.error, isA<TimeoutException>());
      expect(second.error, isA<TimeoutException>());
      verify(host.channels.first.session.close).called(1);
      // The answer to the question comes too late to matter.
      host.goOn();
      await host.pass(_seconds * 60);
      expect(host.doneTypes, ['select_window', 'select_window']);
    });
  });

  group('A MonkeyMux helper that hangs', () {
    withHost('is found one round trip and two seconds after the limit', (
      host,
    ) async {
      host.hangs = true;
      final start = host.async.elapsed;
      final tap = host.tap();
      final create = host.attempt(
        () => host.service.createWindow(host.session, 'work'),
      );
      await host.pass(_seconds * 12);
      expect(tap.at, isNull);
      expect(host.pings.map((at) => at - start), [_seconds * 10]);

      host.hangs = false;
      await host.pass(host.delay * 2);
      expect(tap.at! - start, _seconds * 12 + host.delay * 2);
      expect('${tap.error}', contains('MonkeyMux control command timed out.'));
      expect(create.error, isA<TimeoutException>());
      verify(host.channels.first.session.close).called(1);

      // The channel is opened again, as ever.
      await host.pass(_seconds * 5);
      expect(host.channels, hasLength(2));
      final again = host.tap();
      await host.pass(_seconds);
      expect(again.worked, isTrue);
      expect(host.doneTypes, [
        'select_window',
        'create_window',
        'select_window',
      ]);
    });

    withHost('may answer a moment later than the server', (host) async {
      host.work = const Duration(milliseconds: 11500);
      final tap = host.tap();
      await host.pass(_seconds * 12);
      expect(tap.worked, isTrue);
      expect(host.pings, hasLength(1));
      verifyNever(host.channels.single.session.close);
    });

    withHost('does not cost a busy channel its chats for a slow command', (
      host,
    ) async {
      host.hangs = true;
      final command = host.attempt(
        () => host.service.runClientCommand(host.session, 'work', 'slow'),
      );
      await host.pass(_seconds * 20);
      // Something arrived since the command went out: the channel works.
      host.send({'type': 'window_list', 'status': 'ok', 'windows': <Object>[]});
      await host.pass(_seconds);
      // The service notes both moments on the real clock.
      await Future<void>.delayed(const Duration(milliseconds: 5));
      await host.pass(_seconds * 9);
      expect(command.error, isA<TimeoutException>());
      verifyNever(host.channels.single.session.close);
    });
  });

  group('MonkeyMux commands keep their plain limit', () {
    withHost('with a server that is not known to answer', (host) async {
      host.standStill();
      final start = host.async.elapsed;
      final tap = host.tap();
      final create = host.attempt(
        () => host.service.createWindow(host.session, 'work'),
      );
      await host.pass(_seconds * 60);
      expect(tap.at! - start, _seconds * 10);
      expect(tap.error, isA<TimeoutException>());
      expect(create.error, isA<TimeoutException>());
      expect(host.pings, isEmpty);
      verify(host.channels.first.session.close).called(1);
    }, answersPings: false);

    withHost('on a connection that is over', (host) async {
      host
        ..standStill()
        ..lost = true;
      final start = host.async.elapsed;
      final tap = host.tap();
      await host.pass(_seconds * 60);
      expect(tap.at! - start, _seconds * 10);
      expect(host.pings, isEmpty);
    });

    test('while they have not been sent', () async {
      final host = _Host(installs: false);
      final tap = host.tap();
      await host.pass(_seconds * 60);
      expect(tap.at, _seconds * 30);
      expect(tap.error, isA<TimeoutException>());
      expect(host.pings, isEmpty);
      await host.close();
    });

    withHost('when the answer comes at that very moment', (host) async {
      // The limit fires first, and the answer follows before anything else.
      host.work = _seconds * 10 - host.delay * 2;
      final tap = host.tap();
      await host.pass(_seconds * 10);
      expect(host.pings, hasLength(1));
      expect(tap.worked, isTrue);
      await host.pass(_seconds * 60);
      verifyNever(host.channels.single.session.close);
    });
  });

  withHost('MonkeyMux asks the server nothing while no answer is late', (
    host,
  ) async {
    expect(host.learned, 1);
    host.work = _seconds * 9;
    for (var i = 0; i < 20; i++) {
      final tap = host.tap();
      await host.pass(_seconds * 60);
      expect(tap.worked, isTrue);
    }
    await host.pass(const Duration(hours: 1));
    expect(host.pings, isEmpty);
    expect(host.learned, 1);
  });
}
