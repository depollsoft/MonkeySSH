import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_permission_policy.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/services/acp_recent_sessions_service.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/presentation/controllers/acp_chat_history.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart' as rows;

import '../../helpers/recording_diagnostics_logger.dart';
import '../../support/fake_history_host.dart';
import '../../support/fake_returning_bridge.dart';
import '../../support/memory_settings_service.dart';

const _turns = FakeReturningBridge.turns;

void main() {
  setUpAll(() => registerFallbackValue(Uint8List(0)));

  late AcpSessionKey key;
  late RecordingDiagnosticsLogger diagnostics;
  late AcpSessionManager manager;

  Future<void> until(bool Function() condition) async {
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) fail('nothing came of it');
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
  }

  AcpSessionState state() => manager.state.byKeyValue(key.value)!;
  // A request for permission brings its tool along.
  List<String> shown() => [
    for (final row in FakeReturningBridge.rows(state().timeline))
      if (!row.startsWith('Asked')) row,
  ];

  Future<AcpSessionLaunchResult> attach() => manager.reconnectSession(
    hostId: key.hostId,
    providerId: key.providerId,
    bridgeId: key.bridgeId,
    acpSessionId: key.acpSessionId,
    cwd: '/repo',
  );

  /// Opens the chat of [bridge], which then shows at most its last 30 turns.
  Future<void> open(FakeReturningBridge bridge) async {
    key = FakeReturningBridge.keyOf(bridge.providerId);
    diagnostics = RecordingDiagnosticsLogger();
    manager = AcpSessionManager(
      connector: bridge.connector(diagnostics),
      recentSessions: AcpRecentSessionsService(MemorySettingsService()),
      isProUnlocked: () => true,
      detachedTurnPollInterval: const Duration(milliseconds: 10),
    );
    addTearDown(manager.dispose);
    final turns = bridge.history.turns;
    expect(await attach(), isA<AcpSessionLaunchStarted>());
    expect(shown(), _turns(max(0, turns - 30), turns));
    expect(bridge.hellos.single, isNot(contains('tailBytes')));
    bridge.asked.clear();
  }

  /// Takes the connection away.
  Future<void> leave() =>
      manager.detachSession(key, reason: AcpDetachReason.connectionLost);

  /// Comes back, and returns what the chat showed on the way.
  Future<Set<String>> comeBack() async {
    final seen = <String>{shown().join('|')};
    final changes = manager.states.listen((_) => seen.add(shown().join('|')));
    expect(await attach(), isA<AcpSessionLaunchStarted>());
    await changes.cancel();
    expect(state().status, AcpConnectionStatus.ready);
    return seen;
  }

  void expectEnd(FakeReturningBridge bridge) {
    expect(bridge.hellos.last, containsPair('lastAck', 0));
    expect(bridge.hellos.last, containsPair('tailBytes', 128 * 1024));
    expect(state().earlierMessages, AcpEarlierMessages.onHost);
    expect(state().warning, isNull);
    expect(state().error, isNull);
  }

  void expectAllThatWasMissed(FakeReturningBridge bridge, {int from = 30}) {
    expect(bridge.hellos.last['lastAck'], greaterThan(0));
    expect(bridge.hellos.last, isNot(contains('tailBytes')));
    expect(shown(), _turns(from, bridge.history.turns));
    expect(state().warning, isNull);
  }

  test('a chat that missed a lot comes back with its end', () async {
    final bridge = FakeReturningBridge();
    await open(bridge);
    await leave();
    bridge.addTurns(40);
    expect(await comeBack(), {
      _turns(30, 60).join('|'),
      _turns(90, 100).join('|'),
    });
    expectEnd(bridge);

    // It goes on from there.
    bridge.addTurns(1);
    await until(() => shown().last == 'Answer 100');
    expect(shown(), _turns(90, 101));

    // And the next time too.
    await leave();
    bridge.addTurns(3);
    await comeBack();
    expect(bridge.hellos.last['lastAck'], greaterThan(0));
    expect(shown(), _turns(90, 104));
    await leave();
    bridge.addTurns(40);
    await comeBack();
    expectEnd(bridge);
    expect(shown(), _turns(134, 144));
    // The bridge has all that the agent would say.
    expect(bridge.asked, isEmpty);
  });

  group('a chat gets all that it missed', () {
    test('when that is little', () async {
      final bridge = FakeReturningBridge();
      await open(bridge);
      await leave();
      bridge.addTurns(FakeReturningBridge.recent);
      await comeBack();
      expectAllThatWasMissed(bridge);
      await leave();
      bridge.addTurns(FakeReturningBridge.recent + 1);
      await comeBack();
      expectEnd(bridge);
    });

    test('from an older helper', () async {
      final bridge = FakeReturningBridge()..tellsRecent = false;
      await open(bridge);
      await leave();
      bridge.addTurns(40);
      await comeBack();
      expectAllThatWasMissed(bridge);
    });

    test('when the bridge tells of another chat', () async {
      final bridge = FakeReturningBridge();
      await open(bridge);
      await leave();
      bridge
        ..addTurns(40)
        ..sessionId = 'another';
      await comeBack();
      expectAllThatWasMissed(bridge);
    });

    test('when another device went back in it', () async {
      final bridge = FakeReturningBridge();
      await open(bridge);
      await leave();
      bridge
        ..addTurns(20)
        ..rewindElsewhere(30)
        ..addTurns(40);
      await comeBack();
      expectAllThatWasMissed(bridge);
      expect(state().timeline.endOf, isEmpty);

      // That it was there for is no matter.
      bridge.rewindElsewhere(10);
      await until(() => shown().last == 'Answer 79');
      await leave();
      bridge.addTurns(40);
      await comeBack();
      expectEnd(bridge);
      expect(shown(), _turns(110, 120));
    });

    test('when another device goes back in it as the app attaches', () async {
      final bridge = FakeReturningBridge();
      await open(bridge);
      await leave();
      bridge
        ..addTurns(40)
        ..beforeAttach = () => bridge.rewindElsewhere(50);
      expect(await comeBack(), {
        _turns(30, 60).join('|'),
        _turns(30, 50).join('|'),
      });
      expect(bridge.hellos, hasLength(3));
      expectAllThatWasMissed(bridge);
      expect(state().timeline.endOf, isEmpty);
    });

    test('when the user had scrolled up', () async {
      final bridge = FakeReturningBridge();
      await open(bridge);
      manager.setFollowsLatest(key, follows: false);
      await leave();
      bridge.addTurns(40);
      await comeBack();
      expect(bridge.hellos, hasLength(2));
      expectAllThatWasMissed(bridge);
      manager.setFollowsLatest(key, follows: true);
      await leave();
      bridge.addTurns(40);
      await comeBack();
      expectEnd(bridge);
    });

    test('when the user scrolls up meanwhile', () async {
      final bridge = FakeReturningBridge();
      await open(bridge);
      await leave();
      bridge
        ..addTurns(40)
        ..tailGate = Completer();
      final back = comeBack();
      await until(() => bridge.hellos.length == 2);
      manager.setFollowsLatest(key, follows: false);
      bridge.tailGate!.complete();
      expect(await back, {_turns(30, 60).join('|'), _turns(30, 100).join('|')});
      expect(bridge.hellos, hasLength(3));
      expectAllThatWasMissed(bridge);
    });

    for (final much in [false, true]) {
      test('when the bridge lacks a part of the chat after all'
          '${much ? ', though it sends much' : ''}', () async {
        final bridge = FakeReturningBridge();
        await open(bridge);
        await leave();
        bridge
          ..addTurns(40)
          ..lossy = true;
        if (much) bridge.printMuch();
        expect(await comeBack(), {
          _turns(30, 60).join('|'),
          _turns(30, 100).join('|'),
        });
        expect(bridge.hellos, hasLength(3));
        expectAllThatWasMissed(bridge);
        expect(bridge.asked, isEmpty);
      });
    }
  });

  for (final (turns, from, earlier) in [
    (20, 0, AcpEarlierMessages.none),
    (60, 30, AcpEarlierMessages.onHost),
  ]) {
    test('an end that is cut off leaves the chat as it was, of which '
        '$from turns were not loaded', () async {
      final bridge = FakeReturningBridge(turns: turns);
      await open(bridge);
      expect(state().earlierMessages, earlier);
      await leave();
      bridge
        ..addTurns(40)
        ..tailGate = Completer();
      final back = attach();
      await until(() => bridge.hellos.length == 2);
      // Nothing that the app knows, so it hangs up.
      bridge.channel.send({'type': 'gone'});
      expect(await back, isA<AcpSessionLaunchFailed>());
      expect(shown(), _turns(from, turns));
      expect(state().earlierMessages, earlier);
      bridge.tailGate = null;

      // The user goes up before the next try.
      manager.setFollowsLatest(key, follows: false);
      await comeBack();
      expectAllThatWasMissed(bridge, from: from);
      expect(state().earlierMessages, earlier);
    });
  }

  for (final works in [false, true]) {
    test('a short chat after much output comes back whole'
        '${works ? ' while the agent works' : ''}', () async {
      final bridge = FakeReturningBridge(turns: 3);
      await open(bridge);
      await leave();
      bridge
        ..addTurns(4)
        ..tellMuch()
        ..turn = works ? 'elsewhere' : null;
      await comeBack();
      expect(bridge.hellos, hasLength(2));
      expect(bridge.hellos.last, contains('tailBytes'));
      expect(shown(), _turns(0, 7));
      expect(state().earlierMessages, AcpEarlierMessages.none);
      expect(state().warning, isNull);
      expect(state().promptStatus == AcpPromptStatus.streaming, works);
      expect(bridge.asked, isEmpty);
    });
  }

  test('an end whose connection drops half way comes once', () async {
    final bridge = FakeReturningBridge();
    await open(bridge);
    await leave();
    bridge
      ..addTurns(40)
      ..tailGate = Completer();
    final back = comeBack();
    await until(() => bridge.hellos.length == 2);
    bridge
      ..tailGate = null
      ..channel.drop();
    expect(await back, {_turns(30, 60).join('|'), _turns(90, 100).join('|')});
    expect(bridge.hellos, hasLength(3));
    expectEnd(bridge);
  });

  group('a message', () {
    /// Sends the next prompt, and returns once the agent has it.
    Future<Future<Object?>> send(FakeReturningBridge bridge) async {
      final text = FakeHistoryHost.promptOf(bridge.history.turns);
      final outcome = manager
          .prompt(key, [AcpTextContent(text)])
          .then<Object?>((result) => result, onError: (Object error) => error);
      if (!bridge.losesPrompts) {
        await until(() => bridge.prompts.contains(text));
      }
      return outcome;
    }

    test('whose answer came meanwhile leaves nothing running', () async {
      final bridge = FakeReturningBridge();
      await open(bridge);
      final outcome = await send(bridge);
      bridge.work();
      await until(() => shown().last == 'Tool 60');
      expect(state().promptStatus, AcpPromptStatus.streaming);
      await leave();
      bridge
        ..finish()
        ..addTurns(40);
      await comeBack();
      expectEnd(bridge);
      expect(shown(), _turns(91, 101));
      expect(state().promptStatus, AcpPromptStatus.idle);
      expect(await outcome, isA<Exception>());

      // The next one is answered as ever.
      final next = await send(bridge);
      bridge
        ..work()
        ..finish();
      expect(await next, isNot(isA<Exception>()));
      expect(shown(), _turns(91, 102));
      expect(bridge.prompts, ['Prompt 60', 'Prompt 101']);
    });

    test('whose turn still runs shows that until it ends', () async {
      final bridge = FakeReturningBridge();
      await open(bridge);
      await send(bridge);
      bridge.work();
      await until(() => shown().last == 'Tool 60');
      await leave();
      final turn = bridge.turn;
      bridge
        ..turn = null
        ..addTurns(40)
        ..turn = turn;
      await comeBack();
      expectEnd(bridge);
      expect(shown(), _turns(91, 101));
      expect(state().promptStatus, AcpPromptStatus.streaming);
      bridge.finish();
      await until(() => state().promptStatus == AcpPromptStatus.idle);
      expect(shown(), [..._turns(91, 101), 'Answer 60']);
    });

    for (final (agent, providerId, version) in [
      ('Copilot', AcpBuiltinProviderIds.copilotCli, 1),
      ('Pi', AcpBuiltinProviderIds.pi, 1),
      ('Claude Code', AcpBuiltinProviderIds.claudeAgent, 2),
    ]) {
      for (final own in [true, false]) {
        for (final runs in [true, false]) {
          test('to $agent from ${own ? 'here' : 'another device'} whose turn '
              '${runs ? 'still runs' : 'ended meanwhile'} brings the end of '
              'the chat', () async {
            final bridge = FakeReturningBridge(
              providerId: providerId,
              version: version,
            );
            await open(bridge);
            if (own) {
              await send(bridge);
              bridge.work();
            } else {
              bridge
                ..askElsewhere()
                ..turn = 'elsewhere'
                ..addTurns(1);
            }
            final before = shown().length;
            await until(() => shown().length > before);
            expect(state().promptStatus, AcpPromptStatus.streaming);
            await leave();
            // All of it is of that one turn.
            bridge.addTurns(40, prompts: false);
            if (!runs) bridge.finish();
            await comeBack();
            expectEnd(bridge);
            expect(bridge.hellos, hasLength(2));
            expect(shown(), hasLength(3 * FakeReturningBridge.shortTail));
            expect(
              state().promptStatus,
              runs ? AcpPromptStatus.streaming : AcpPromptStatus.idle,
            );
            if (runs) bridge.finish();
            await until(() => state().promptStatus == AcpPromptStatus.idle);
            expect(shown(), contains('Answer 100'));
            if (own) expect(shown().last, 'Answer 60');
            expect(bridge.asked, isNot(contains('session/load')));
          });
        }
      }
    }

    for (final up in [true, false]) {
      test('leaves what it used with its copy of the chat'
          '${up ? ', also if that comes back' : ''}', () async {
        final bridge = FakeReturningBridge(
          providerId: AcpBuiltinProviderIds.claudeAgent,
          version: 2,
        );
        await open(bridge);
        await send(bridge);
        bridge
          ..work()
          ..finish(tokens: 1);
        await until(() => state().lastTurnUsage?.totalTokens == 1);
        await leave();
        bridge
          ..addTurns(40)
          ..tailGate = Completer();
        final back = attach();
        await until(() => bridge.hellos.length == 2);
        if (up) manager.setFollowsLatest(key, follows: false);
        bridge.tailGate!.complete();
        expect(await back, isA<AcpSessionLaunchStarted>());
        expect(bridge.hellos, hasLength(up ? 3 : 2));
        expect(state().lastTurnUsage?.totalTokens, up ? 1 : null);
      });
    }

    test(
      'whose turn ends while the new end comes leaves what it used',
      () async {
        final bridge = FakeReturningBridge(
          providerId: AcpBuiltinProviderIds.claudeAgent,
          version: 2,
        );
        await open(bridge);
        for (final up in [true, false]) {
          await send(bridge);
          bridge
            ..work()
            ..finish(tokens: 1);
          await until(() => state().lastTurnUsage?.totalTokens == 1);
          await send(bridge);
          bridge.work();
          await leave();
          bridge
            ..addTurns(40, prompts: false)
            ..tailGate = Completer();
          final attaches = bridge.hellos.length;
          final back = attach();
          await until(() => bridge.hellos.length > attaches);
          expect(state().lastTurnUsage?.totalTokens, 1);
          bridge.finish(tokens: 2);
          if (up) manager.setFollowsLatest(key, follows: false);
          bridge.tailGate!.complete();
          bridge.tailGate = null;
          expect(await back, isA<AcpSessionLaunchStarted>());
          await until(() => state().lastTurnUsage?.totalTokens == 2);
          manager.setFollowsLatest(key, follows: true);
        }
      },
    );

    for (final lost in [true, false]) {
      test('sent just before the connection went is there once '
          '(${lost ? 'lost on the way' : 'arrived'})', () async {
        final bridge = FakeReturningBridge();
        await open(bridge);
        bridge.losesPrompts = lost;
        await send(bridge);
        await until(() => shown().last == 'Prompt 60');
        await leave();
        if (!lost) {
          bridge
            ..work()
            ..finish();
        }
        bridge.addTurns(40, prompts: !lost);
        await comeBack();
        expect(bridge.hellos.last['lastAck'], greaterThan(0));
        expect(shown(), [
          ..._turns(30, 60),
          if (!lost) ..._turns(60, 101),
          if (lost) ...[
            'Prompt 60',
            for (final row in _turns(60, 100))
              if (!row.startsWith('Prompt')) row,
          ],
        ]);
        expect(state().promptStatus, AcpPromptStatus.idle);
      });
    }

    for (final starts in [false, true]) {
      test(
        'lost while a subagent ${starts ? 'began' : 'went on'} is still there',
        () async {
          final bridge = FakeReturningBridge();
          await open(bridge);
          bridge.losesPrompts = true;
          await send(bridge);
          await until(() => shown().last == 'Prompt 60');
          starts ? bridge.startSubagent() : bridge.goOnBeside();
          await until(() => shown().last != 'Prompt 60');
          await leave();
          bridge.addTurns(40, prompts: false);
          await comeBack();
          expect(bridge.hellos.last['lastAck'], greaterThan(0));
          expect(shown(), containsAllInOrder(['Prompt 60', 'Answer 99']));
        },
      );
    }

    for (final found in [false, true]) {
      test('lost while the turn that it steers went on is still there'
          '${found ? ', also if the turn ran before' : ''}', () async {
        final bridge = FakeReturningBridge();
        await open(bridge);
        await send(bridge);
        bridge.work();
        await until(() => shown().last == 'Tool 60');
        if (found) {
          await leave();
          await comeBack();
        }
        bridge.losesPrompts = true;
        await send(bridge);
        await until(() => state().timeline.queuedPrompts.isNotEmpty);
        final steer = state().timeline.queuedPrompts.single;
        expect(
          await manager.steerQueuedPrompt(key, steer.messageId!),
          AcpSteeringOutcome.injected,
        );
        bridge.work();
        await until(() => shown().last == 'Answer 60');
        expect(shown(), contains('Prompt 61'));
        await leave();
        bridge
          ..finish()
          ..addTurns(40, prompts: false);
        await comeBack();
        expect(bridge.hellos.last['lastAck'], greaterThan(0));
        expect(
          shown(),
          containsAllInOrder(['Prompt 61', 'Answer 60', 'Answer 100']),
        );
        expect(state().promptStatus, AcpPromptStatus.idle);

        // That the agent does not answer it could be seen by now.
        await leave();
        bridge.addTurns(40);
        await comeBack();
        expectEnd(bridge);
      });
    }

    test('of another device is known to have arrived', () async {
      final bridge = FakeReturningBridge();
      await open(bridge);
      bridge.askElsewhere();
      await until(() => shown().last == 'Prompt 60');
      await leave();
      bridge.addTurns(40);
      await comeBack();
      expectEnd(bridge);
      expect(shown(), _turns(90, 100));
    });

    test('of which the agent has shown work is there once', () async {
      final bridge = FakeReturningBridge();
      await open(bridge);
      await send(bridge);
      bridge.work();
      await until(() => shown().last == 'Tool 60');
      await leave();
      // The end that comes begins before it.
      bridge
        ..finish()
        ..tellsRecent = true
        ..addTurns(FakeReturningBridge.recent + 1);
      final before = bridge.history.turns;
      await comeBack();
      expectEnd(bridge);
      final chat = AcpChatHistory(
        request: (request) => manager.requestHistory(key, request),
        available: () => manager.pagesHistory(key),
      );
      addTearDown(chat.dispose);
      expect(await _scrollToStart(chat, state, until), _turns(0, before));
    });

    for (final (name, given, up) in [
      ('', _turns(90, 101), false),
      (', also if that is not taken', _turns(30, 101), true),
    ]) {
      test('sent while the new end comes shows at once and goes out once'
          '$name', () async {
        final bridge = FakeReturningBridge();
        await open(bridge);
        await leave();
        bridge
          ..addTurns(40)
          ..tailGate = Completer();
        final back = attach();
        await until(() => bridge.hellos.length == 2);
        List<String> waiting() => [
          for (final prompt in state().timeline.queuedPrompts)
            for (final block in prompt.content.whereType<AcpTextContent>())
              block.text,
        ];
        Future<Object?> prompt(String text) => manager
            .prompt(key, [AcpTextContent(text)])
            .then<Object?>(
              (result) => result,
              onError: (Object error) => error,
            );
        final outcome = prompt('Prompt 100');
        final takenBack = prompt('Not this');
        expect(waiting(), ['Prompt 100', 'Not this']);
        expect(shown(), _turns(30, 60));
        manager.cancelQueuedPrompt(
          key,
          state().timeline.queuedPrompts.last.messageId!,
        );
        expect(await takenBack, isA<AcpQueuedPromptCancelledException>());
        expect(waiting(), ['Prompt 100']);

        if (up) manager.setFollowsLatest(key, follows: false);
        bridge.tailGate!.complete();
        final seen = <String>{};
        final changes = manager.states.listen(
          (_) => seen.add([...shown(), ...waiting()].last),
        );
        expect(await back, isA<AcpSessionLaunchStarted>());
        await until(() => bridge.prompts.isNotEmpty);
        await changes.cancel();
        expect(seen, {'Prompt 100'});
        bridge
          ..work()
          ..finish();
        expect(await outcome, isNot(isA<Exception>()));
        await until(() => shown().last == 'Answer 100');
        expect(bridge.prompts, ['Prompt 100']);
        expect(waiting(), isEmpty);
        expect(shown(), given);
      });
    }

    test('that waits to be sent goes out once, after all that was '
        'missed', () async {
      final bridge = FakeReturningBridge();
      await open(bridge);
      await leave();
      bridge.addTurns(40);
      final outcome = manager
          .prompt(key, const [AcpTextContent('Prompt 100')])
          .then<Object?>((result) => result, onError: (Object error) => error);
      await attach();
      await until(() => bridge.prompts.isNotEmpty);
      bridge
        ..work()
        ..finish();
      expect(await outcome, isNot(isA<Exception>()));
      expect(bridge.prompts, ['Prompt 100']);
      expectAllThatWasMissed(bridge);
    });
  });

  test('a request for permission that came meanwhile shows once and can be '
      'answered', () async {
    final bridge = FakeReturningBridge();
    await open(bridge);
    await leave();
    bridge
      ..addTurns(40)
      ..ask('may-i');
    await comeBack();
    expectEnd(bridge);
    await until(() => state().pendingPermissions.isNotEmpty);
    final request = state().pendingPermissions.single;
    expect(bridge.answers, isEmpty);
    await manager.respondToPermission(key, request.requestKey, 'yes');
    await until(() => bridge.answers.isNotEmpty);
    expect(bridge.answers, [
      {
        'outcome': {'outcome': 'selected', 'optionId': 'yes'},
      },
    ]);
    await until(() => state().pendingPermissions.isEmpty);
  });

  test('a chat with a request for permission gets all that it missed, with '
      'word that another device answered it', () async {
    final bridge = FakeReturningBridge();
    await open(bridge);
    bridge.ask('may-i');
    await until(() => state().pendingPermissions.isNotEmpty);
    bridge.addTurns(1);
    await until(() => shown().last == 'Answer 60');
    await leave();
    bridge
      ..answerElsewhere('may-i')
      ..addTurns(40);
    await comeBack();
    await until(() => state().pendingPermissions.isEmpty);
    expectAllThatWasMissed(bridge);
    await leave();
    bridge.addTurns(40);
    await comeBack();
    expectEnd(bridge);
  });

  test('going up afterwards brings all of the chat, without a gap or a '
      'repeat', () async {
    final bridge = FakeReturningBridge();
    await open(bridge);
    final chat = AcpChatHistory(
      request: (request) => manager.requestHistory(key, request),
      available: () => manager.pagesHistory(key),
    );
    addTearDown(chat.dispose);
    // The user had read up to the start, and went back to the end.
    expect(await _scrollToStart(chat, state, until), _turns(0, 60));
    chat.showLatest();
    final last = chat.view(state()).entries.last.id;
    chat.show(firstRow: last, lastRow: last, nearStart: false, nearEnd: true);
    await leave();
    bridge.addTurns(40);
    chat.view(state());
    await comeBack();
    expectEnd(bridge);
    expect(await _scrollToStart(chat, state, until), _turns(0, 100));
    expect(bridge.asked, isEmpty);
  });

  test('what came is marked as unread', () async {
    final bridge = FakeReturningBridge();
    await open(bridge);
    // Nobody looks at it in between.
    final sources = <(Object?, int)>{};
    for (var absence = 0; absence < 3; absence++) {
      sources.add((state().timeline.source, 0));
      await leave();
      bridge.addTurns(40);
      await comeBack();
      expect(sources, hasLength(absence + 1));
      expect(state().timeline.endOf, sources);
    }

    // What a rewind leaves can be from before.
    bridge.rewindElsewhere(50);
    await until(() => shown().lastOrNull == 'Answer 129');
    expect(state().timeline.endOf, isEmpty);
    final rewound = state().timeline;
    await leave();
    bridge.addTurns(40);
    await comeBack();
    expectEnd(bridge);
    expect(state().timeline.endOf, {(rewound.source, rewound.rewinds)});
  });

  test('what came with a gap is not all marked as unread', () async {
    final bridge = FakeReturningBridge();
    await open(bridge);
    final before = state().timeline;
    manager.setFollowsLatest(key, follows: false);
    await leave();
    bridge
      ..addTurns(40)
      ..forget();
    await comeBack();
    expect(bridge.hellos.last, containsPair('lastAck', 0));
    expect(shown(), _turns(70, 100));
    expect(state().timeline.source, isNot(same(before.source)));
    expect(state().timeline.endOf, isEmpty);
  });

  test('tools and settings of the chat are kept', () async {
    final bridge = FakeReturningBridge();
    await open(bridge);
    await manager.setPermissionPolicy(key, AcpPermissionPolicy.yolo);
    await leave();
    bridge.addTurns(40);
    await comeBack();
    expectEnd(bridge);
    expect(state().permissionPolicy, AcpPermissionPolicy.yolo);
    expect(manager.state.selected?.key, key);
  });
}

List<String> _rowsOf(AcpChatHistoryView view) => [
  for (final entry in view.entries)
    switch (entry) {
      rows.AcpUserPromptEntry(:final parts) =>
        (parts.single as rows.AcpTextPart).text,
      rows.AcpAssistantMessageEntry(:final markdown) => markdown,
      rows.AcpToolCallEntry(:final toolCall) => toolCall.title,
      _ => '$entry',
    },
];

/// Goes up in [chat] until its first message is there, and returns all rows
/// that came by. The chat can let go of those far below the reader.
Future<List<String>> _scrollToStart(
  AcpChatHistory chat,
  AcpSessionState Function() state,
  Future<void> Function(bool Function()) until,
) async {
  final seen = <String>[];
  while (true) {
    final view = chat.view(state());
    final first = seen.firstOrNull;
    seen.insertAll(0, _rowsOf(view).takeWhile((row) => row != first));
    if (!view.hasEarlier) return seen;
    chat.show(
      firstRow: view.entries.first.id,
      lastRow: view.entries.last.id,
      nearStart: true,
      nearEnd: false,
    );
    await until(
      () =>
          chat.view(state()).entries.first.id != view.entries.first.id ||
          !chat.view(state()).hasEarlier,
    );
  }
}
