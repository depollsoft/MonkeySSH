import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/services/agent_list_command_channel.dart';
import 'package:monkeyssh/domain/services/ssh_exec_queue.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/domain/services/windows_remote_powershell.dart';

import '../../helpers/mock_ssh_exec_session.dart';
import '../../helpers/mocks.dart';

const _ready = '__flutty_agent_list_ready__\n';

/// The host's end of a channel: what the app wrote, and a way to answer.
class _Host extends MockSessionWithChannel {
  _Host(this.commandLine);

  final String commandLine;
  final StringBuffer written = StringBuffer();
  final _stdout = StreamController<Uint8List>();
  bool closed = false;

  @override
  Stream<Uint8List> get stdout => _stdout.stream;
  @override
  Stream<Uint8List> get stderr => const Stream.empty();
  @override
  Future<void> get done => _stdout.done;
  @override
  void write(Uint8List data) => written.write(utf8.decode(data));
  @override
  void close() => closed = true;

  void send(String text) => _stdout.add(utf8.encode(text));
  void answer(int id, String output, {bool complete = true}) =>
      send('$id ${utf8.encode(output).length}${complete ? '' : '+'}\n$output');
  void hangUp() => unawaited(_stdout.close());

  int get commands => '__flutty_run '.allMatches('$commandLine$written').length;
}

({SshSession session, List<_Host> hosts}) _fakeHosts() {
  final client = MockSshClient();
  final hosts = <_Host>[];
  when(() => client.execute(any(), pty: any(named: 'pty')))
      .thenAnswer((call) async {
        hosts.add(_Host(call.positionalArguments.first as String));
        return hosts.last;
      });
  return (session: _session(client), hosts: hosts);
}

SshSession _session(SSHClient client) => SshSession(
  connectionId: 1,
  hostId: 1,
  client: client,
  config: const SshConnectionConfig(
    hostname: 'example.com',
    port: 22,
    username: 'demo',
  ),
);

AgentListCommandChannel _channel(SshSession session) => AgentListCommandChannel(
  session,
  answerTimeout: const Duration(seconds: 10),
);

/// Collects the answers to [commands], and null for one that has to run on its
/// own, in the order in which they come.
List<(String, AgentListAnswer?)> _run(
  AgentListCommandChannel channel,
  List<String> commands,
) {
  final answers = <(String, AgentListAnswer?)>[];
  for (final command in commands) {
    unawaited(channel.run(command).then((a) => answers.add((command, a))));
  }
  return answers;
}

/// The process that answers in [_onRealHost].
late ProcessExecSession _realHost;

/// Runs [body] on a channel to a real shell, [executable] with [arguments] and
/// the command line, and checks that the process ends when the channel closes.
Future<void> _onRealHost(
  String executable,
  List<String> arguments,
  Map<String, String> environment,
  Future<void> Function(AgentListCommandChannel channel) body, {
  bool windows = false,
}) async {
  final client = MockSshClient();
  final hosts = <int>[];
  when(() => client.execute(any(), pty: any(named: 'pty')))
      .thenAnswer((call) async {
        final process = await Process.start(executable, [
          ...arguments,
          call.positionalArguments.first as String,
        ], environment: environment);
        hosts.add(process.pid);
        return _realHost = ProcessExecSession(process);
      });
  final session = _session(client);
  if (windows) {
    when(() => client.remoteVersion)
        .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
  }
  expect(session.remoteIsWindows, windows);
  await body(
    AgentListCommandChannel(session, answerTimeout: const Duration(seconds: 2)),
  );
  expect(hosts, hasLength(1));
  await _expectGone(hosts.single);
}

/// Waits for the process [pid] to end.
Future<void> _expectGone(int pid) async {
  for (var attempt = 0; attempt < 100; attempt++) {
    final ProcessResult result;
    if (Platform.isWindows) {
      result = await Process.run('tasklist', ['/FI', 'PID eq $pid', '/NH']);
      if (!'${result.stdout}'.contains(' $pid ')) return;
    } else {
      result = await Process.run('kill', ['-0', '$pid']);
      if (result.exitCode != 0) return;
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  Process.killPid(pid, ProcessSignal.sigkill);
  fail('A process is left behind.');
}

/// The most intervals of [log], lines of `start` and `end`, open at one time.
int _mostAtOnce(String log) {
  var now = 0;
  var most = 0;
  for (final line in const LineSplitter().convert(log)) {
    now += line.trim() == 'start' ? 1 : -1;
    if (now > most) most = now;
  }
  return most;
}

/// Registers tests of the channel that lists several agents' sessions.
void registerDomainServicesAgentListCommandChannelTests() {
  group('agent_list_command_channel', () {
    setUpAll(() => registerFallbackValue(Uint8List(0)));
    tearDown(resetQueuedSshExecsForTesting);

    group('frames', () {
      test('hold any bytes, however the chunks fall', () async {
        const tricky = '1 5\n2 -\n$_ready\r\u0000 größe 界 🙂';
        final size = utf8.encode(tricky).length;
        final bytes = utf8.encode(
          'Welcome\n3 4\n$_ready'
          '7 $size\n$tricky'
          '1 0\n'
          '2 -\n'
          '12 2+\nen12 3\nend',
        );
        for (var chunk = 1; chunk <= bytes.length; chunk++) {
          final frames = await Stream.fromIterable([
            for (var i = 0; i < bytes.length; i += chunk)
              Uint8List.sublistView(
                bytes,
                i,
                (i + chunk).clamp(0, bytes.length),
              ),
          ]).transform(agentListFrames()).toList();
          expect(frames, [
            (id: 7, output: tricky, complete: true),
            (id: 1, output: '', complete: true),
            (id: 2, output: null, complete: true),
            (id: 12, output: 'en', complete: false),
            (id: 12, output: 'end', complete: true),
          ], reason: 'chunks of $chunk');
        }
      });

      test('end with an error at anything else', () async {
        final frames = Stream.value(utf8.encode('$_ready${'1 2\nok'}oops\n'))
            .transform(agentListFrames());
        await expectLater(
          frames,
          emitsInOrder([
            (id: 1, output: 'ok', complete: true),
            emitsError(isFormatException),
            emitsDone,
          ]),
        );
      });
    });

    test('commands share one low-priority job until no agent has another', () {
      fakeAsync((time) {
        final (:session, :hosts) = _fakeHosts();
        final channel = _channel(session);
        final answers = _run(channel, ['a', 'b', 'c']);
        var lowRan = false;
        var normalRan = false;
        session
            .runQueuedExec(
              () async => lowRan = true,
              priority: SshExecPriority.low,
            )
            .ignore();
        session.runQueuedExec(() async => normalRan = true).ignore();
        time.elapse(Duration.zero);
        expect(normalRan, isTrue);
        expect(hosts.single.commands, 3);

        hosts.single
          ..send(_ready)
          ..answer(1, 'B')
          ..answer(0, 'A');
        time.flushMicrotasks();
        expect(answers, [
          ('b', (output: 'B', timedOut: false)),
          ('a', (output: 'A', timedOut: false)),
        ]);
        answers.addAll(_run(channel, ['after a']));
        hosts.single.answer(2, 'C');
        time.elapse(const Duration(seconds: 1));
        expect(hosts.single.closed, isFalse);
        final follow = _run(channel, ['after c']);
        hosts.single
          ..answer(3, '')
          ..answer(4, 'E');
        time.flushMicrotasks();
        expect(follow, [('after c', (output: 'E', timedOut: false))]);
        expect(lowRan, isFalse);

        time.elapse(const Duration(milliseconds: 150));
        expect(hosts.single.closed, isTrue);
        expect(lowRan, isTrue);
        expect(activeQueuedSshExecCountForTesting(1), 0);
        hosts.single.hangUp();
        time.elapse(const Duration(seconds: 3));
      });
    });

    test('the command line has the first commands, unless they are long', () {
      fakeAsync((time) {
        final (:session, :hosts) = _fakeHosts();
        final channel = _channel(session);
        final long = 'ö' * 4000;
        _run(channel, ['short', long, 'also short']);
        time.elapse(Duration.zero);
        final host = hosts.single;
        expect(host.commandLine, contains('__flutty_run 0 '));
        expect(host.commandLine, contains('__flutty_run 2 '));
        expect(utf8.encode(host.commandLine), hasLength(lessThan(9000)));
        expect('${host.written}', "__flutty_run 1 '$long' &\n__flutty_end\n");
        _run(channel, ['later']);
        expect(
          '${host.written}',
          endsWith("\n__flutty_run 3 'later' &\n__flutty_end\n"),
        );
        host.hangUp();
        time.elapse(const Duration(seconds: 3));
      });
    });

    test('an idle channel leaves, and the next command opens another', () {
      fakeAsync((time) {
        final (:session, :hosts) = _fakeHosts();
        final channel = _channel(session);
        for (final round in [0, 1]) {
          final answers = _run(channel, ['command']);
          time.elapse(Duration.zero);
          hosts[round]
            ..send(_ready)
            ..answer(round, 'ok')
            ..hangUp();
          time.elapse(const Duration(seconds: 3));
          expect(answers.single.$2?.output, 'ok');
        }
        expect(hosts, hasLength(2));
      });
    });

    for (final (reason, fail) in <(String, void Function(_Host))>[
      ('stays silent', (_) {}),
      ('closes the channel', (host) => host.hangUp()),
      (
        'is killed after an answer',
        (host) => host
          ..send(_ready)
          ..answer(0, 'ok')
          ..hangUp(),
      ),
      ('answers something else', (host) => host.send('${_ready}not found\n')),
      ('cannot run a script', (host) => host.send('${_ready}1 -\n0 2\nok')),
    ]) {
      test('a host that $reason goes back to one command at a time', () {
        fakeAsync((time) {
          final (:session, :hosts) = _fakeHosts();
          final answers = _run(_channel(session), ['a', 'b']);
          time.elapse(Duration.zero);
          fail(hosts.single);
          time.elapse(const Duration(seconds: 5));
          expect(answers, hasLength(2));
          expect(answers.where((a) => a.$2 == null), isNotEmpty);

          // And that for the rest of the connection.
          final later = _run(_channel(session), ['a']);
          time.elapse(const Duration(seconds: 3));
          expect(later.single.$2, isNull);
          expect(hosts, hasLength(1));
          expect(activeQueuedSshExecCountForTesting(1), 0);
        });
      });
    }

    test('commands that hang end with what they wrote, a slow one goes on', () {
      fakeAsync((time) {
        final (:session, :hosts) = _fakeHosts();
        final channel = _channel(session);
        final answers = _run(channel, [
          'quick',
          'hangs',
          'hangs later',
          'slow',
        ]);
        time.elapse(Duration.zero);
        final host = hosts.single
          ..send(_ready)
          ..answer(0, 'ok');
        expect('${host.written}', isEmpty);
        void askedAfterFiveSeconds(Map<int, String> parts) {
          final before = '${host.written}';
          time.elapse(const Duration(milliseconds: 4999));
          expect('${host.written}', before);
          time.elapse(const Duration(milliseconds: 1));
          expect(
            '${host.written}',
            [
              before,
              for (final id in parts.keys) '__flutty_send $id +\n',
              '__flutty_end\n',
            ].join(),
          );
          parts.forEach((id, part) => host.answer(id, part, complete: false));
          time.flushMicrotasks();
        }

        askedAfterFiveSeconds({1: '', 2: 'part', 3: 'a'});
        expect(answers, [('quick', (output: 'ok', timedOut: false))]);
        askedAfterFiveSeconds({1: '', 2: 'part', 3: 'ab'});
        expect(answers.skip(1), [('hangs', (output: '', timedOut: true))]);
        askedAfterFiveSeconds({2: 'part', 3: 'ab'});
        expect(answers.skip(2), [
          ('hangs later', (output: 'part', timedOut: true)),
        ]);
        askedAfterFiveSeconds({3: 'abc'});
        host.answer(3, 'abcd');
        time.elapse(const Duration(milliseconds: 200));
        expect(answers.skip(3), [('slow', (output: 'abcd', timedOut: false))]);
        verify(host.channel.destroy).called(1);

        // The next list still runs side by side.
        _run(_channel(session), ['quick']);
        time.elapse(Duration.zero);
        expect(hosts, hasLength(2));
      });
    });

    test('a host that falls silent ends the commands that wait', () {
      fakeAsync((time) {
        final (:session, :hosts) = _fakeHosts();
        final channel = _channel(session);
        final answers = _run(channel, ['quick', 'lost']);
        time.elapse(Duration.zero);
        hosts.single
          ..send(_ready)
          ..answer(0, 'ok');
        time.elapse(const Duration(milliseconds: 10100));
        expect(answers.last, ('lost', (output: '', timedOut: true)));

        // The channel is not refused, but the next one cannot open.
        when(() => session.client.execute(any(), pty: any(named: 'pty')))
            .thenThrow(StateError('closed'));
        final later = _run(channel, ['later']);
        time.elapse(Duration.zero);
        expect(later, [('later', null)]);
      });
    });

    test('commands that never got their turn run on their own', () {
      fakeAsync((time) {
        final (:session, :hosts) = _fakeHosts();
        final answers = _run(_channel(session), [
          'quick',
          for (var i = 0; i < 5; i++) 'hangs',
        ]);
        time.elapse(Duration.zero);
        hosts.single
          ..send(_ready)
          ..answer(0, 'ok');
        time.elapse(const Duration(seconds: 11));
        expect(answers.skip(1), everyElement(('hangs', null)));
        expect(answers, hasLength(6));
      });
    });

    test('a channel that never falls silent ends after a minute', () {
      fakeAsync((time) {
        final (:session, :hosts) = _fakeHosts();
        final answers = _run(_channel(session), ['endless']);
        time.elapse(Duration.zero);
        hosts.single.send('${_ready}0 999\n');
        for (var second = 0; second < 59; second++) {
          time.elapse(const Duration(seconds: 1));
          hosts.single.send('.');
        }
        expect(answers, isEmpty);
        time.elapse(const Duration(seconds: 1));
        expect(answers, [('endless', null)]);
        verify(hosts.single.channel.destroy).called(1);
        expect(activeQueuedSshExecCountForTesting(1), 0);
      });
    });

    group('on a real sh', () {
      late Directory folder;
      setUp(() async {
        folder = await Directory.systemTemp.createTemp('agent-list-');
        addTearDown(() => folder.delete(recursive: true));
      });
      Future<void> onSh(
        Future<void> Function(AgentListCommandChannel channel) body, {
        bool ownProcessGroup = true,
        Map<String, String> programs = const {},
      }) async {
        final temporary = Directory('${folder.path}/tmp')..createSync();
        final bin = Directory('${folder.path}/bin')..createSync();
        for (final MapEntry(key: name, value: body) in programs.entries) {
          final program = File('${bin.path}/$name')
            ..writeAsStringSync('#!/bin/sh\n$body\n');
          await Process.run('chmod', ['+x', program.path]);
        }
        await _onRealHost(
          // OpenSSH gives each command a process group of its own.
          'perl',
          ['-e', '${ownProcessGroup ? 'setpgrp; ' : ''}exec @ARGV', 'sh', '-c'],
          {
            'TMPDIR': temporary.path,
            'SHELL': '/bin/sh',
            'PATH': '${bin.path}:${Platform.environment['PATH']}',
          },
          body,
        );
        expect(temporary.listSync(), isEmpty);
        // Every part of the shell has the commands, and so the folder, in its
        // arguments.
        for (var attempt = 0; ; attempt++) {
          final all = await Process.run('ps', ['-A', '-ww', '-o', 'args=']);
          if (!'${all.stdout}'.contains(folder.path)) break;
          expect(attempt, lessThan(50), reason: 'A shell is left behind.');
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      }

      test('commands run side by side, but at most four', () async {
        await onSh((channel) async {
          final log = File('${folder.path}/log');
          final answers = await Future.wait([
            for (var i = 0; i < 10; i++)
              channel.run(
                'echo start >>"${log.path}"; sleep 0.3; '
                "echo end >>\"${log.path}\"; printf 'it'\\''s 100%% \\\\ $i\\n\\n'",
              ),
          ]);
          expect(answers, [
            for (var i = 0; i < 10; i++)
              (output: "it's 100% \\ $i\n\n", timedOut: false),
          ]);
          expect(_mostAtOnce(log.readAsStringSync()), 4);
        });
      });

      test('a command that hangs holds back no other', () async {
        late int sleep;
        await onSh((channel) async {
          final hangs = channel.run(r'echo $$; exec sleep 600');
          expect((await channel.run('echo ok'))?.output, 'ok\n');
          // From here on commands go through stdin.
          expect(
            (await channel.run("printf '%s\n' ' a\n\\b'\necho c"))?.output,
            ' a\n\\b\nc\n',
          );
          expect((await channel.run('exit 3'))?.output, '');
          expect(
            await channel.run(
              r'for i in 1 2 3 4 5 6 7 8; do echo $i; sleep 0.5; done',
            ),
            (output: '1\n2\n3\n4\n5\n6\n7\n8\n', timedOut: false),
          );
          final hung = await hangs;
          expect(hung?.timedOut, isTrue);
          sleep = int.parse(hung!.output);
        });
        await _expectGone(sleep);
      });

      test('a command asked about just after its end harms no other', () async {
        await onSh((channel) async {
          final slow = channel.run('sleep 1; echo slow');
          expect((await channel.run('echo ok'))?.output, 'ok\n');
          _realHost.write(utf8.encode('__flutty_send 1 +\n__flutty_end\n'));
          expect((await slow)?.output, 'slow\n');
        });
      });

      test('a command that comes in two halves stays whole', () async {
        // Only busybox loses the first half when a child ends in between.
        const busybox =
            r'command -v busybox && exec busybox sh "$@"; exec /bin/sh "$@"';
        await onSh(programs: {'sh': busybox}, (channel) async {
          final slow = channel.run('sleep 0.5; echo slow');
          // Keeps the channel open.
          final last = channel.run('sleep 1.5; echo last');
          expect((await channel.run('echo ok'))?.output, 'ok\n');
          _realHost.write(utf8.encode('export HALF=first; '));
          expect((await slow)?.output, 'slow\n');
          await Future<void>.delayed(const Duration(milliseconds: 200));
          expect((await channel.run(r'echo "$HALF"'))?.output, 'first\n');
          expect((await last)?.output, 'last\n');
        });
      });

      for (final (name, programs) in [
        ('without mktemp', {'mktemp': 'exit 127'}),
        ('without mkfifo', {'mkfifo': 'exit 127'}),
        (
          'with a full disk',
          {'df': 'echo; echo "/dev/a 99999 99979 20 99% /"'},
        ),
      ]) {
        test('a host $name runs each command on its own', () async {
          await onSh(programs: programs, (channel) async {
            expect(
              await Future.wait([channel.run('echo 1'), channel.run('echo 2')]),
              [null, null],
            );
            expect(await channel.run('echo 3'), isNull);
          });
        });
      }

      test('a command whose file is lost runs on its own', () async {
        await onSh((channel) async {
          final slow = channel.run('sleep 1; echo slow');
          expect((await channel.run('echo ok'))?.output, 'ok\n');
          expect(await channel.run(r'rm "$TMPDIR"/*/2; echo lost'), isNull);
          expect((await slow)?.output, 'slow\n');
        });
      });

      test('a list that is cut off leaves nothing behind', () async {
        await onSh(ownProcessGroup: false, (channel) async {
          final answers = await Future.wait([
            channel.run('echo ok'),
            for (var i = 0; i < 9; i++)
              channel.run('sleep 3; echo late >"${folder.path}/$i"'),
          ]);
          expect(answers.first?.output, 'ok\n');
          expect(answers.skip(1), everyElement(isNull));
        });
        // Without a process group, the commands that run then end on their own.
        expect(folder.listSync().whereType<File>(), hasLength(4));
      });
    }, skip: Platform.isWindows ? 'needs a POSIX host' : null);

    group('on a real PowerShell', () {
      // The buffer and the way out that every list script has.
      String script(String body) => powerShellUtf8OutputScript('$body;');
      Future<void> onPowerShell(
        Future<void> Function(AgentListCommandChannel channel) body,
      ) async {
        await _onRealHost('cmd', ['/c'], const {}, body, windows: true);
      }

      test('scripts run side by side, but at most four', () async {
        await onPowerShell((channel) async {
          final answers = await Future.wait([
            for (var i = 0; i < 10; i++)
              channel.run(
                script(
                  r'$at=[DateTime]::UtcNow.Ticks; Start-Sleep -Milliseconds 300; '
                  '[void]\$__flOut.Append("größe $i \$at \$([DateTime]::UtcNow.Ticks)")',
                ),
              ),
          ]);
          final events = <(int, String)>[];
          for (final (i, answer) in answers.indexed) {
            final parts = answer!.output.split(' ');
            expect(parts.take(2), ['größe', '$i']);
            events
              ..add((int.parse(parts[2]), 'start'))
              ..add((int.parse(parts[3]), 'end'));
          }
          events.sort((a, b) => a.$1.compareTo(b.$1));
          expect(_mostAtOnce(events.map((e) => e.$2).join('\n')), 4);
        });
      }, tags: ['windows-ci']);

      test('a script that hangs or breaks holds back no other', () async {
        await onPowerShell((channel) async {
          String send(String text) =>
              '[void]\$__flOut.Append($text);'
              '$powerShellUtf8OutputEpilogue[void]\$__flOut.Clear();';
          final hangs = channel.run(script('${send('"part"')}Start-Sleep 600'));
          final slow = channel.run(
            script(
              'foreach(\$i in 1..8){${send(r'"$i"')}'
              'Start-Sleep -Milliseconds 500}',
            ),
          );
          final broken = channel.run('this is ( not a script');
          expect(
            (await channel.run(script(r'[void]$__flOut.Append("ok")')))?.output,
            'ok',
          );
          expect(await broken, isNull);
          expect(await slow, (output: '12345678', timedOut: false));
          expect(await hangs, (output: 'part', timedOut: true));
        });
      }, tags: ['windows-ci']);
    }, skip: Platform.isWindows ? null : 'needs Windows');
  });
}
