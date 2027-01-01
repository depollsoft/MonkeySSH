// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/services/monkeymux_installer_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';

import '../../helpers/mocks.dart';

class _MockInstaller extends Mock implements MonkeyMuxInstallerService {}

class _MockByteSink extends Mock implements StreamSink<Uint8List> {}

typedef _Arrival = ({Map<String, Object?> frame, Duration at});

/// A server behind a link that carries [bytesPerSecond] and takes [trip] there
/// and back. What is written arrives in order.
class _Host {
  _Host(
    this.async, {
    this.bytesPerSecond = 125000,
    this.trip = const Duration(milliseconds: 50),
    this.pingAnswer = 'pong',
  }) {
    registerFallbackValue(Uint8List(0));
    final installer = _MockInstaller();
    final client = MockSshClient();
    session =
        SshSession(
            connectionId: _nextConnectionId++,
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
    when(() => installer.ensureInstalled(session)).thenAnswer(
      (_) async => const MonkeyMuxInstallation(
        executablePath: '/home/tester/.monkeyssh/bin/monkeymux',
        platform: 'linux-amd64',
        version: '0.1.271',
      ),
    );
    when(() => client.execute(any(), pty: any(named: 'pty')))
        .thenAnswer((_) async => _connect());
    service = MonkeyMuxService(
      installer: installer,
      agentSessionMetadataPeriodicRefreshInterval: Duration.zero,
    );
  }

  /// The service keeps its state by connection, also between tests, so these
  /// are ids that no other test uses.
  static var _nextConnectionId = 770000;

  final FakeAsync async;
  final int bytesPerSecond;
  Duration trip;

  /// The type of the answer to a ping, or null for none. The first ping of a
  /// connection gets a real one, without which no chat opens.
  final String? pingAnswer;
  late final SshSession session;
  late final MonkeyMuxService service;

  /// The lines written to each connection, as they were written.
  final written = <List<String>>[];
  final arrivals = <_Arrival>[];
  late StreamController<Uint8List> _output;
  late Completer<void> _done;
  var _busyUntil = Duration.zero;

  MockSSHSession _connect() {
    // ignore: close_sinks
    final output = _output = StreamController<Uint8List>();
    final lines = <String>[];
    written.add(lines);
    var pings = 0;
    final sink = _MockByteSink();
    when(sink.close).thenAnswer((_) async {});
    final control = MockSSHSession();
    when(() => control.stdout).thenAnswer((_) => output.stream);
    when(() => control.stderr).thenAnswer((_) => const Stream.empty());
    when(() => control.stdin).thenAnswer((_) => sink);
    final done = _done = Completer<void>();
    when(() => control.done).thenAnswer((_) => done.future);
    when(control.close).thenReturn(null);
    void send(Map<String, Object?> frame) {
      if (!output.isClosed) {
        output.add(utf8.encode('${jsonEncode(frame)}\n'));
      }
    }

    when(() => control.write(any())).thenAnswer((invocation) {
      final bytes = invocation.positionalArguments.single as Uint8List;
      final line = utf8.decode(bytes);
      expect(line, endsWith('\n'));
      expect('\n'.allMatches(line), hasLength(1));
      lines.add(line);
      final now = async.elapsed;
      final start = now > _busyUntil ? now : _busyUntil;
      _busyUntil =
          start +
          Duration(microseconds: bytes.length * 1000000 ~/ bytesPerSecond);
      Timer(_busyUntil - now + trip ~/ 2, () {
        final frame = jsonDecode(line) as Map<String, Object?>;
        arrivals.add((frame: frame, at: async.elapsed));
        final answer = switch (frame['type']) {
          'ping' => pings++ == 0 ? 'pong' : pingAnswer,
          'acp_stream_open' => 'acp_stream_opened',
          _ => null,
        };
        if (answer == null) return;
        Timer(
          trip ~/ 2,
          () => send({
            'id': frame['id'],
            'type': answer,
            if (answer == 'error') 'error': 'unsupported command',
          }),
        );
      });
    });
    send({
      'type': 'hello',
      'version': '0.1.271',
      'capabilities': ['acp-stream-v1'],
    });
    return control;
  }

  /// Tells the app that the server closed [stream].
  void closeStream(String stream) => _output.add(
    utf8.encode(
      '${jsonEncode({'type': 'acp_stream_closed', 'stream': stream})}\n',
    ),
  );

  void dropConnection() {
    unawaited(_output.close());
    _done.complete();
  }

  MonkeyMuxAcpStream open(String bridgeId) {
    MonkeyMuxAcpStream? stream;
    unawaited(service.openAcpStream(session, bridgeId).then((s) => stream = s));
    async.elapse(const Duration(seconds: 1));
    stream!.output.listen((_) {}, onError: (_) {});
    return stream!;
  }

  /// All input that arrived for the [index]th stream opened.
  String inputOf(int index) => arrivals
      .where((a) => a.frame['type'] == 'acp_stream_write')
      .where((a) => a.frame['stream'] == 'a${index + 1}')
      .map((a) => a.frame['data']! as String)
      .join();

  Duration arrivalOf(bool Function(Map<String, Object?> frame) test) =>
      arrivals.firstWhere((a) => test(a.frame)).at;

  Iterable<String> get typesWritten =>
      written.last.map((line) => (jsonDecode(line) as Map)['type']! as String);
}

final _random = Random(1);

/// A bridge line with a photo of [size] characters.
String _photo(int size) =>
    '{"photo":"${base64Encode(Uint8List.fromList(List.generate(size * 3 ~/ 4, (_) => _random.nextInt(256))))}"}\n';

/// Compares long texts without printing them.
void _expectInput(String actual, String expected) {
  expect(actual.length, expected.length);
  expect(actual == expected, isTrue, reason: 'other text of the same length');
}

final Matcher _soon = lessThan(const Duration(milliseconds: 1500));

void _run(void Function(FakeAsync async) body) =>
    fakeAsync(body, initialTime: clock.now());

void registerDomainServicesMonkeymuxChatInputTests() {
  group('long chat input', () {
    test('a command written meanwhile arrives soon', () {
      _run((async) {
        final host = _Host(async);
        final chat = host.open('a' * 32) as MonkeyMuxAcpTextInput;
        final photo = _photo(4000000);
        final start = async.elapsed;
        chat.writeText(photo);
        for (final second in [1, 10, 25]) {
          async.elapse(start + Duration(seconds: second) - async.elapsed);
          final asked = async.elapsed;
          unawaited(
            host.service
                .runClientCommand(host.session, 'work', 'at-$second')
                .then<void>((_) {}, onError: (_) {}),
          );
          async.elapse(const Duration(seconds: 2));
          final arrived = host.arrivalOf(
            (frame) => '${frame['command']}'.contains('at-$second'),
          );
          expect(arrived - asked, _soon);
        }
        async.elapse(const Duration(seconds: 30));
        _expectInput(host.inputOf(0), photo);
      });
    });

    for (final (bytesPerSecond, trip) in [
      (32000, 0),
      (125000, 300),
      (1250000, 50),
      (6250000, 0),
      (6250000, 300),
    ]) {
      test('takes no longer at $bytesPerSecond bytes/s and $trip ms', () {
        Duration arrivalIn(_Host host, void Function(String photo) send) {
          final photo = _photo(4000000);
          final start = host.async.elapsed;
          send(photo);
          host.async.elapse(const Duration(minutes: 3));
          _expectInput(host.inputOf(0), photo);
          return host.arrivals
                  .lastWhere((a) => a.frame['type'] == 'acp_stream_write')
                  .at -
              start;
        }

        _run((async) {
          final host = _Host(
            async,
            bytesPerSecond: bytesPerSecond,
            trip: Duration(milliseconds: trip),
          );
          final chat = host.open('a' * 32) as MonkeyMuxAcpTextInput;
          final took = arrivalIn(host, chat.writeText);
          // A new connection sends 14 KB at first and twice as much with each
          // round trip.
          final roundTrips =
              log(min(4000000, bytesPerSecond * trip / 1000) / 14000 + 1) / ln2;
          final least =
              4000000 / bytesPerSecond +
              (max(0, roundTrips) + 0.5) * trip / 1000;
          expect(took.inMicroseconds / 1e6, lessThan(least * 1.05));
        });
      });
    }

    test('short input goes out at once, as it is', () {
      _run((async) {
        final host = _Host(async, bytesPerSecond: 1000);
        final texts = ['{"a":"é\u{1F600}"}\n', _photo(100000), '{"b":1}\n'];
        final chat = host.open('a' * 32) as MonkeyMuxAcpTextInput;
        final before = host.written.last.length;
        texts.forEach(chat.writeText);
        expect(host.written.last.skip(before), [
          for (final text in texts)
            '${jsonEncode({'type': 'acp_stream_write', 'stream': 'a1', 'data': text})}\n',
        ]);
      });
    });

    test('what a chat sends afterwards arrives behind it, once', () {
      _run((async) {
        final host = _Host(async);
        final chat = host.open('a' * 32) as MonkeyMuxAcpTextInput;
        final photo = _photo(1000000);
        chat.writeText(photo);
        async.elapse(const Duration(seconds: 1));
        chat.writeText('{"cancel":1}\n');
        final second = _photo(300000);
        chat.writeText(second);
        async.elapse(const Duration(seconds: 1));
        chat.writeText('{"later":1}\n');
        async.elapse(const Duration(seconds: 30));
        _expectInput(
          host.inputOf(0),
          '$photo{"cancel":1}\n$second{"later":1}\n',
        );
        // Nothing waits any more, so short input goes out as always.
        final before = host.written.last.length;
        chat.writeText('{"last":1}\n');
        expect(host.written.last, hasLength(before + 1));
      });
    });

    test('two chats take turns', () {
      _run((async) {
        final host = _Host(async);
        final first = host.open('a' * 32) as MonkeyMuxAcpTextInput;
        final second = host.open('b' * 32) as MonkeyMuxAcpTextInput;
        final photos = [_photo(1000000), _photo(1000000)];
        first.writeText(photos.first);
        async.elapse(const Duration(seconds: 1));
        second.writeText(photos.last);
        async.elapse(const Duration(seconds: 5));
        expect(host.inputOf(0).length, greaterThan(300000));
        expect(host.inputOf(1).length, greaterThan(250000));
        async.elapse(const Duration(seconds: 30));
        _expectInput(host.inputOf(0), photos.first);
        _expectInput(host.inputOf(1), photos.last);
      });
    });

    test('characters made of two code units stay whole', () {
      _run((async) {
        final host = _Host(async);
        final chat = host.open('a' * 32) as MonkeyMuxAcpTextInput;
        final text = '{"x":"${'\u{1F600}' * 100000}"}\n';
        chat.writeText(text);
        async.elapse(const Duration(seconds: 60));
        _expectInput(host.inputOf(0), text);
      });
    });

    test('text that takes more bytes than characters counts by its bytes', () {
      _run((async) {
        final host = _Host(async);
        final chat = host.open('a' * 32) as MonkeyMuxAcpTextInput;
        final text = '{"x":"${'\u6587' * 300000}"}\n';
        final before = host.written.last.length;
        chat.writeText(text);
        final atOnce = utf8.encode(host.written.last.skip(before).join());
        expect(atOnce.length, lessThan(200000));
        async.elapse(const Duration(seconds: 20));
        _expectInput(host.inputOf(0), text);
      });
    });

    test('a photo right behind another one is as fast as the link', () {
      _run((async) {
        final host = _Host(
          async,
          bytesPerSecond: 6250000,
          trip: const Duration(milliseconds: 300),
        );
        final chat = host.open('a' * 32) as MonkeyMuxAcpTextInput;
        final photos = [_photo(4000000), _photo(1300000)];
        Duration send(String photo) {
          final start = async.elapsed;
          chat.writeText(photo);
          async.elapse(const Duration(seconds: 5));
          return host.arrivals
                  .lastWhere((a) => a.frame['type'] == 'acp_stream_write')
                  .at -
              start;
        }

        send(photos.first);
        // 0.21 s for the bytes, 0.15 s for the way.
        expect(send(photos.last), lessThan(const Duration(milliseconds: 500)));
        _expectInput(host.inputOf(0), photos.join());
      });
    });

    test('a link that gets a longer way meanwhile stays in use', () {
      _run((async) {
        final host = _Host(async, bytesPerSecond: 1250000);
        final chat = host.open('a' * 32) as MonkeyMuxAcpTextInput;
        final photo = _photo(12000000);
        chat.writeText(photo);
        async.elapse(const Duration(seconds: 2));
        host.trip = const Duration(seconds: 2);
        async.elapse(const Duration(seconds: 60));
        _expectInput(host.inputOf(0), photo);
      });
    });

    test('an error counts as an answer', () {
      _run((async) {
        final host = _Host(async, pingAnswer: 'error');
        final chat = host.open('a' * 32) as MonkeyMuxAcpTextInput;
        final photo = _photo(1000000);
        chat.writeText(photo);
        // 128 KiB to start with, so that a fast link is busy at once.
        final atOnce = host.written.last
            .where((line) => line.contains('acp_stream_write'))
            .join();
        expect(atOnce.length, inInclusiveRange(128 * 1024, 150 * 1024));
        async.elapse(const Duration(seconds: 20));
        _expectInput(host.inputOf(0), photo);
      });
    });

    test('without any answer, all of it goes out after 30 seconds', () {
      _run((async) {
        final host = _Host(async, pingAnswer: null);
        final chat = host.open('a' * 32) as MonkeyMuxAcpTextInput;
        final photo = _photo(1000000);
        chat.writeText(photo);
        async.elapse(const Duration(seconds: 29));
        expect(host.inputOf(0).length, lessThan(200000));
        async.elapse(const Duration(seconds: 20));
        _expectInput(host.inputOf(0), photo);
        // The server is known now.
        final next = _photo(1000000);
        chat.writeText(next);
        async.elapse(const Duration(seconds: 20));
        _expectInput(host.inputOf(0), '$photo$next');
      });
    });

    test('a chat that closes meanwhile sends the rest first', () {
      _run((async) {
        final host = _Host(async);
        final chat = host.open('a' * 32);
        final photo = _photo(1000000);
        (chat as MonkeyMuxAcpTextInput).writeText(photo);
        async.elapse(const Duration(seconds: 2));
        chat.close();
        expect(host.typesWritten.last, 'acp_stream_close');
        async.elapse(const Duration(seconds: 20));
        _expectInput(host.inputOf(0), photo);
        expect(host.typesWritten.last, 'acp_stream_close');
      });
    });

    test('a chat that the server closed sends no more', () {
      _run((async) {
        final host = _Host(async);
        final closed = host.open('a' * 32) as MonkeyMuxAcpTextInput;
        final other = host.open('b' * 32) as MonkeyMuxAcpTextInput;
        final photo = _photo(300000);
        closed.writeText(_photo(1000000));
        other.writeText(photo);
        async.elapse(const Duration(seconds: 1));
        host.closeStream('a1');
        async.flushMicrotasks();
        final before = host.written.last.length;
        async.elapse(const Duration(seconds: 20));
        expect(
          host.written.last.skip(before).where((l) => l.contains('"a1"')),
          isEmpty,
        );
        _expectInput(host.inputOf(1), photo);
        expect(() => closed.writeText('x'), throwsA(anything));
      });
    });

    test('nothing of it goes to the next connection', () {
      _run((async) {
        final host = _Host(async);
        final chat = (host.open('a' * 32) as MonkeyMuxAcpTextInput)
          ..writeText(_photo(1000000));
        async.elapse(const Duration(seconds: 2));
        host.dropConnection();
        async.elapse(const Duration(seconds: 5));
        final sent = host.written.first.length;
        final next = host.open('a' * 32) as MonkeyMuxAcpTextInput;
        final photo = _photo(300000);
        next.writeText(photo);
        async.elapse(const Duration(seconds: 20));
        expect(host.written.first.length, sent);
        final input = host.written
            .skip(1)
            .expand((lines) => lines)
            .map((line) => jsonDecode(line) as Map<String, Object?>)
            .where((frame) => frame['type'] == 'acp_stream_write')
            .map((frame) => frame['data']! as String);
        _expectInput(input.join(), photo);
        expect(() => chat.writeText('x'), throwsA(anything));
      });
    });
  });
}
