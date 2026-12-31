import 'dart:async';
import 'dart:convert';
import 'dart:developer' show reachabilityBarrier;
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart' as domain;
import 'package:monkeyssh/domain/services/acp_late_picture_loader.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/presentation/controllers/acp_chat_history.dart';
import 'package:monkeyssh/presentation/models/acp_fork_points.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart';

import '../../support/fake_acp_session_manager.dart';
import '../../support/fake_history_host.dart';

/// Has the garbage collector go through the whole heap.
Future<void> _collectGarbage() async {
  final since = reachabilityBarrier;
  var garbage = <List<int>>[];
  while (reachabilityBarrier < since + 2) {
    await Future<void>.delayed(Duration.zero);
    garbage.add(List.filled(100000, 0));
    if (garbage.length == 100) garbage = [];
  }
}

/// A manager of chats that all have the conversation that [host] keeps.
class _Manager extends FakeAcpSessionManager {
  _Manager(this.host, {required super.sessions});

  final FakeHistoryHost host;

  @override
  bool pagesHistory(AcpSessionKey key) => true;

  @override
  Future<String> requestHistory(
    AcpSessionKey key,
    Map<String, Object?> request,
  ) => host.request(request);
}

void main() {
  /// What the reader sees of each row.
  String describe(AcpTimelineEntry row) => switch (row) {
    AcpUserPromptEntry(:final parts) => (parts.single as AcpTextPart).text,
    AcpAssistantMessageEntry(:final markdown) => markdown,
    AcpToolCallEntry(:final toolCall) => toolCall.title,
    _ => row.runtimeType.toString(),
  };

  List<String> rowsOf(AcpChatHistoryView view) => [
    for (final row in view.entries) describe(row),
  ];

  List<String> turns(int from, int to) => [
    for (var turn = from; turn < to; turn++)
      ...FakeHistoryHost.rowsOfTurn(turn),
  ];

  /// Every dot of the rail: what is not loaded before, the rows, and what is
  /// not loaded after.
  List<String> dotsOf(AcpChatHistoryView view) => [
    for (final prompt in view.earlierPrompts) prompt.text,
    for (final row in view.entries)
      if (row is AcpUserPromptEntry) describe(row),
    for (final prompt in view.laterPrompts) prompt.text,
  ];

  List<String> allPrompts(int turns) => [
    for (var turn = 0; turn < turns; turn++) FakeHistoryHost.promptOf(turn),
  ];

  late FakeHistoryHost host;
  late domain.AcpTimelineBuilder live;
  late AcpChatHistory history;
  late AcpSessionState session;
  final pages = <domain.AcpTimeline>[];
  var available = true;

  void start({
    int turns = 40,
    int liveTurns = 5,
    int liveMaxEntries = 2000,
    int maxEntries = 3000,
    int maxPagesBytes = 24 * 1024 * 1024,
    Duration retryDelay = const Duration(milliseconds: 5),
    AcpEarlierMessages earlierMessages = AcpEarlierMessages.onHost,
    bool sendsRewinds = true,
    bool hasCursors = false,
    void Function(FakeHistoryHost host)? then,
  }) {
    host = FakeHistoryHost(
      turns: turns,
      sendsRewinds: sendsRewinds,
      hasCursors: hasCursors,
    );
    then?.call(host);
    pages.clear();
    live = host.live(turns: liveTurns, maxEntries: liveMaxEntries);
    available = true;
    history = AcpChatHistory(
      request: host.request,
      available: () => available,
      onPage: pages.add,
      maxEntries: maxEntries,
      maxPagesBytes: maxPagesBytes,
      retryDelay: retryDelay,
    );
    addTearDown(history.dispose);
    session = FakeHistoryHost.session(
      live.snapshot(),
      earlierMessages: earlierMessages,
    );
  }

  AcpChatHistoryView view() => history.view(session);

  /// Waits for every request on its way to be answered.
  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 2));

  /// The chat gets [updates].
  void comes(List<Map<String, Object?>> updates) {
    FakeHistoryHost.apply(live, updates);
    session = FakeHistoryHost.session(live.snapshot());
  }

  /// The agent goes on with a turn.
  void liveTurn() {
    FakeHistoryHost.apply(live, host.addTurn());
    session = FakeHistoryHost.session(live.snapshot());
  }

  /// The reader is at the row described as [row].
  void reads(String row, {bool nearStart = false, bool nearEnd = false}) {
    final id = view().entries.firstWhere((it) => describe(it) == row).id;
    history.show(
      firstRow: id,
      lastRow: id,
      nearStart: nearStart,
      nearEnd: nearEnd,
    );
  }

  Future<void> open(int turn) async {
    final prompt = [
      ...view().earlierPrompts,
      ...view().laterPrompts,
    ].firstWhere((it) => it.text == FakeHistoryHost.promptOf(turn));
    await history.open(prompt);
  }

  /// Has the chat show what it has until it asks for nothing more.
  Future<void> catchUp() async {
    for (var asked = -1; asked != host.requests.length;) {
      asked = host.requests.length;
      view();
      await settle();
    }
  }

  /// The reader goes on to the newest messages.
  Future<void> readOn() async {
    for (var page = 0; page < 10 && view().hasLater; page++) {
      reads(rowsOf(view()).last, nearEnd: true);
      await catchUp();
    }
  }

  test('lists every prompt before any of them is loaded', () async {
    start();
    expect(rowsOf(view()), turns(35, 40));
    await settle();
    expect(rowsOf(view()), turns(35, 40));
    expect(dotsOf(view()), allPrompts(40));
    expect(view().hasEarlier, isTrue);
    expect(view().needsAgent, isFalse);
    expect(host.pageRequests, isEmpty);
  });

  test('gives up pages of a conversation that is here whole anew', () async {
    start();
    view();
    await settle();
    await open(5);
    expect(history.isDetached, isTrue);
    final asked = host.pageRequests.length;
    // Whoever gets the pictures of a page hears of it.
    expect(pages, hasLength(asked));
    host.replace(turns: 3);
    live = host.live(turns: 3);
    session = FakeHistoryHost.session(
      live.snapshot(),
      earlierMessages: AcpEarlierMessages.none,
    );
    view();
    await settle();
    expect(rowsOf(view()), turns(0, 3));
    expect(dotsOf(view()), allPrompts(3));
    expect(history.isDetached, isFalse);
    expect(host.pageRequests, hasLength(asked));
  });

  test('scrolling back goes on to the first message', () async {
    start();
    view();
    await settle();
    for (var page = 0; page < 10 && view().hasEarlier; page++) {
      final before = rowsOf(view());
      reads(before.first, nearStart: true);
      await settle();
      final after = rowsOf(view());
      expect(after.length, greaterThan(before.length));
      expect(after.sublist(after.length - before.length), before);
      expect(dotsOf(view()), allPrompts(40));
    }
    expect(rowsOf(view()), turns(0, 40));
    expect(view().hasEarlier, isFalse);
    expect(view().hasLater, isFalse);
    expect(view().earlierPrompts, isEmpty);
    final ids = [for (final row in view().entries) row.id];
    expect(ids.toSet(), hasLength(ids.length));
    // 105 positions in pages of 15.
    expect(host.pageRequests, hasLength(7));
  });

  test('asks for one page at a time', () async {
    start();
    view();
    await settle();
    final first = rowsOf(view()).first;
    for (var frame = 0; frame < 5; frame++) {
      reads(first, nearStart: true);
    }
    await settle();
    expect(host.pageRequests, hasLength(1));
  });

  test('opens any prompt, and goes on from there to the newest', () async {
    start();
    view();
    await settle();
    await open(10);
    expect(rowsOf(view()), turns(10, 15));
    expect(dotsOf(view()), allPrompts(40));
    expect(view().hasEarlier, isTrue);
    expect(view().hasLater, isTrue);
    expect(history.isDetached, isTrue);
    expect(view().opened?.entryId, view().entries.first.id);

    // Up from there.
    reads('Prompt 10', nearStart: true);
    await settle();
    expect(rowsOf(view()), turns(5, 15));

    // And down until the live messages follow.
    for (var page = 0; page < 10 && view().hasLater; page++) {
      reads(rowsOf(view()).last, nearEnd: true);
      await settle();
      expect(dotsOf(view()), allPrompts(40));
    }
    expect(rowsOf(view()), turns(5, 40));
    expect(history.isDetached, isFalse);
    liveTurn();
    expect(rowsOf(view()), turns(5, 41));
  });

  test('loads both ways at once', () async {
    start();
    view();
    await settle();
    await open(15);
    for (var page = 0; page < 3; page++) {
      final all = rowsOf(view());
      history.show(
        firstRow: view().entries.first.id,
        lastRow: view().entries.last.id,
        nearStart: true,
        nearEnd: true,
      );
      await settle();
      expect(rowsOf(view()), containsAll(all));
      expect(dotsOf(view()), allPrompts(40));
    }
    expect(rowsOf(view()), turns(0, 40));
  });

  test('a prompt next to the live messages keeps them', () async {
    start();
    view();
    await settle();
    await open(32);
    expect(rowsOf(view()), turns(32, 40));
    expect(history.isDetached, isFalse);
    expect(view().opened?.entryId, view().entries.first.id);
  });

  test('opens a second prompt in place of the first', () async {
    start();
    view();
    await settle();
    await open(20);
    final first = view().opened!.serial;
    await open(3);
    expect(rowsOf(view()), turns(3, 8));
    expect(view().opened!.serial, isNot(first));
    await open(30);
    expect(rowsOf(view()), turns(30, 40));
  });

  test('opens a live prompt from elsewhere in the conversation', () async {
    start();
    view();
    await settle();
    await open(10);
    liveTurn();
    // One just before the live messages, which its page must not repeat.
    await open(33);
    expect(rowsOf(view()), turns(33, 41));
    expect(history.isDetached, isFalse);

    await open(10);
    await open(37);
    expect(rowsOf(view()), turns(35, 41));
    final opened = view().opened!.entryId;
    expect(
      describe(view().entries.firstWhere((row) => row.id == opened)),
      'Prompt 37',
    );
  });

  test('a chat built anew that starts sooner is not shown twice', () async {
    start();
    view();
    await settle();
    await open(20);
    reads('Answer 24', nearEnd: true);
    await settle();
    expect(rowsOf(view()), turns(20, 30));
    live = host.live(turns: 12);
    session = FakeHistoryHost.session(live.snapshot());
    expect(rowsOf(view()), turns(20, 30));
    view();
    await settle();
    reads('Answer 29', nearEnd: true);
    await settle();
    expect(rowsOf(view()), turns(20, 40));
    expect(history.isDetached, isFalse);

    // Or before the pages start.
    await open(3);
    await open(25);
    live = host.live(turns: 20);
    session = FakeHistoryHost.session(live.snapshot());
    view();
    await settle();
    if (history.isDetached) {
      reads(rowsOf(view()).last, nearEnd: true);
      await settle();
    }
    expect(rowsOf(view()), turns(20, 40));
  });

  test('asks once for what follows when the live part has no place', () async {
    start();
    live = domain.AcpTimelineBuilder();
    session = FakeHistoryHost.session(live.snapshot());
    view();
    await settle();
    await open(36);
    expect(rowsOf(view()), turns(36, 40));
    reads('Answer 39', nearEnd: true);
    await settle();
    final requests = host.requests.length;
    for (var frame = 0; frame < 3; frame++) {
      reads('Answer 39', nearEnd: true);
      await settle();
    }
    expect(host.requests, hasLength(requests));
  });

  test('only the prompt asked for last is opened', () async {
    start();
    view();
    await settle();
    final prompts = view().earlierPrompts;
    await Future.wait([history.open(prompts[4]), history.open(prompts[20])]);
    expect(rowsOf(view()).first, 'Prompt 20');
  });

  test('goes back to the newest messages at once', () async {
    start();
    view();
    await settle();
    await open(10);
    liveTurn();
    expect(rowsOf(view()), turns(10, 15));
    history.showLatest();
    expect(rowsOf(view()), turns(35, 41));
    expect(view().opened, isNull);
  });

  test('lists a prompt sent while the reader is elsewhere', () async {
    start();
    view();
    await settle();
    await open(10);
    liveTurn();
    view();
    await settle();
    expect(dotsOf(view()), allPrompts(41));
  });

  test('keeps what the live timeline drops under the pages', () async {
    start(liveMaxEntries: 15);
    view();
    await settle();
    reads('Prompt 35', nearStart: true);
    await settle();
    expect(rowsOf(view()), turns(30, 40));
    for (var turn = 0; turn < 8; turn++) {
      liveTurn();
      expect(rowsOf(view()), turns(30, 41 + turn));
      expect(dotsOf(view()), allPrompts(41 + turn));
    }
    // Every live entry has changed since, and the way up still goes on.
    reads('Prompt 30', nearStart: true);
    await settle();
    expect(rowsOf(view()), turns(25, 48));
  });

  test('keeps a trimmed picture available as long as its row', () async {
    start(liveMaxEntries: 15);
    view();
    await settle();
    reads('Prompt 35', nearStart: true);
    await settle();
    expect(rowsOf(view()), turns(30, 40));
    comes([
      {
        'sessionUpdate': 'agent_message_chunk',
        'messageId': 'answer-39',
        'content': {
          'type': 'image',
          'mimeType': 'image/png',
          'data': '',
          'latePicture': {'hash': 'a' * 64, 'size': 100000},
        },
      },
    ]);
    view();
    final picture = acpTimelinePictures(session.timeline).single;
    expect(picture.latePicture, isNotNull);
    pages.clear();
    for (var i = 0; i < 6; i++) {
      liveTurn();
      view();
    }
    expect(acpTimelinePictures(session.timeline), isEmpty);
    expect(pages.expand(acpTimelinePictures), contains(same(picture)));
  });

  test('lists the prompts that the live timeline dropped', () async {
    start(
      turns: 5,
      liveMaxEntries: 15,
      earlierMessages: AcpEarlierMessages.none,
    );
    view();
    await settle();
    expect(host.requests, isEmpty, reason: 'All of it is here.');
    for (var turn = 0; turn < 3; turn++) {
      liveTurn();
      session = session.copyWith(earlierMessages: AcpEarlierMessages.none);
      view();
      await settle();
      expect(dotsOf(view()), allPrompts(6 + turn));
    }
    reads(rowsOf(view()).first, nearStart: true);
    await settle();
    expect(rowsOf(view()), turns(0, 8));
  });

  test('lets go of the far end of a long run and brings it back', () async {
    start(turns: 200, maxEntries: 150);
    view();
    await settle();
    while (!history.isDetached) {
      reads(rowsOf(view()).first, nearStart: true);
      await settle();
      expect(dotsOf(view()), allPrompts(200));
    }
    final top = rowsOf(view()).first;
    for (var page = 0; page < 20; page++) {
      reads(rowsOf(view()).first, nearStart: true);
      await settle();
      expect(view().entries.length, lessThanOrEqualTo(165));
      expect(dotsOf(view()), allPrompts(200));
    }
    expect(rowsOf(view()), isNot(contains(top)));
    while (history.isDetached) {
      reads(rowsOf(view()).last, nearEnd: true);
      await settle();
      expect(view().entries.length, lessThanOrEqualTo(165));
      expect(dotsOf(view()), allPrompts(200));
    }
    expect(rowsOf(view()).last, 'Answer 199');
  });

  test('never drops the rows on screen', () async {
    start(turns: 60, maxEntries: 30);
    view();
    await settle();
    // The reader stays while pages come.
    for (var page = 0; page < 4; page++) {
      reads('Prompt 57', nearStart: true);
      await settle();
      expect(rowsOf(view()), contains('Prompt 57'));
      expect(rowsOf(view()), contains('Answer 59'));
    }
  });

  for (final (what, maxEntries, maxPagesBytes, said) in [
    ('entries', 60, 24 * 1024 * 1024, 'Said'),
    ('bytes', 3000, 200 * 1024, 'Said ${'x' * 10000}'),
  ]) {
    test('lets go of the newest $what for a reader at the start', () async {
      start(
        turns: 15,
        liveMaxEntries: 15,
        maxEntries: maxEntries,
        maxPagesBytes: maxPagesBytes,
      );
      view();
      await settle();
      while (view().hasEarlier) {
        reads(rowsOf(view()).first, nearStart: true);
        await settle();
      }
      reads('Prompt 0', nearStart: true);
      var most = 0;
      for (var message = 0; message < 200; message++) {
        comes([
          {
            'sessionUpdate': 'agent_message_chunk',
            'messageId': 'said-$message',
            'content': {'type': 'text', 'text': said},
          },
        ]);
        most = math.max(most, view().entries.length);
      }
      expect(rowsOf(view()).first, 'Prompt 0');
      expect(history.isDetached, isTrue);
      expect(view().hasLater, isTrue);
      expect(most, lessThan(100));
    });
  }

  test('starts anew when the host replaced the conversation', () async {
    start();
    view();
    await settle();
    await open(10);
    host.replace(turns: 40);
    reads('Prompt 14', nearEnd: true);
    await settle();
    await catchUp();
    // The live messages show until the chat has the new conversation.
    expect(history.isDetached, isFalse);
    expect(rowsOf(view()), turns(35, 40));
    view();
    await settle();
    await open(10);
    expect(rowsOf(view()), turns(10, 15));
  });

  group('a rewind elsewhere', () {
    /// Has the agent go back to where the conversation had [turns] turns, and
    /// the chat hear of it.
    Future<void> rewindTo(int turns, {required bool isInSight}) async {
      if (isInSight) {
        FakeHistoryHost.apply(live, host.rewind(turns: turns));
      } else {
        await host.rewindLive(live, turns: turns);
      }
      session = FakeHistoryHost.session(live.snapshot());
      await catchUp();
    }

    for (final (turnsLeft, isInSight) in [(37, true), (25, false)]) {
      test('to turn $turnsLeft leaves the reader where they are', () async {
        start();
        view();
        await settle();
        await open(10);
        reads('Tool 11');
        await rewindTo(turnsLeft, isInSight: isInSight);
        expect(rowsOf(view()), turns(10, 15));
        expect(dotsOf(view()), allPrompts(turnsLeft));

        // The conversation goes on from there, also with what comes.
        liveTurn();
        await catchUp();
        await readOn();
        expect(rowsOf(view()), turns(10, turnsLeft + 1));
        expect(dotsOf(view()), allPrompts(turnsLeft + 1));
        expect(history.isDetached, isFalse);
        expect(history.lostPlaces, 0);
        reads('Prompt 10', nearStart: true);
        await catchUp();
        expect(rowsOf(view()), turns(5, turnsLeft + 1));
      });
    }

    test('removes no more than the agent did', () async {
      start();
      view();
      await settle();
      await open(10);
      reads('Tool 11');
      await rewindTo(13, isInSight: false);
      expect(rowsOf(view()), turns(10, 13));
      expect(dotsOf(view()), allPrompts(13));
      liveTurn();
      await catchUp();
      await readOn();
      expect(
        rowsOf(view()).skipWhile((row) => row != 'Prompt 10'),
        turns(10, 14),
      );
      expect(history.isDetached, isFalse);
    });

    test('shows the end to a reader of what it removed', () async {
      start();
      view();
      await settle();
      await open(10);
      reads('Tool 11');
      await rewindTo(8, isInSight: false);
      expect(history.isDetached, isFalse);
      expect(rowsOf(view()), turns(3, 8));
      expect(dotsOf(view()), allPrompts(8));
      expect(history.lostPlaces, 1);
    });

    test('shows the end to a reader of live messages it removed', () async {
      start();
      view();
      await settle();
      reads('Prompt 36');
      // What the reader is at stays, then goes.
      await rewindTo(38, isInSight: true);
      expect(history.lostPlaces, 0);
      await rewindTo(20, isInSight: false);
      expect(rowsOf(view()), turns(15, 20));
      expect(history.lostPlaces, 1);
    });

    test('shows the end to a reader below the pages it leaves', () async {
      for (final (row, lost) in [('Prompt 39', 1), ('Prompt 36', 0)]) {
        start();
        view();
        await settle();
        reads('Prompt 35', nearStart: true);
        await settle();
        reads(row);
        expect(rowsOf(view()), turns(30, 40));
        await rewindTo(38, isInSight: true);
        expect(rowsOf(view()).last, 'Answer 37');
        expect(history.isDetached, isFalse);
        expect(history.lostPlaces, lost);
        expect(dotsOf(view()), allPrompts(38));
      }
    });

    test('keeps the pages with the live messages after them', () async {
      start();
      view();
      await settle();
      reads('Prompt 35', nearStart: true);
      await settle();
      reads('Prompt 31');
      expect(rowsOf(view()), turns(30, 40));
      FakeHistoryHost.apply(live, host.rewind(turns: 37));
      session = FakeHistoryHost.session(live.snapshot());
      // Nothing goes away until the host has answered.
      expect(rowsOf(view()), turns(30, 37));
      await catchUp();
      expect(rowsOf(view()), turns(30, 37));
      expect(dotsOf(view()), allPrompts(37));
      expect(host.pageRequests, hasLength(1));
      liveTurn();
      expect(rowsOf(view()), turns(30, 38));
    });

    test('leaves a page alone when the rest of it does not come', () async {
      start();
      view();
      await settle();
      await open(10);
      reads('Prompt 10');
      host.rewind(turns: 13);
      reads('Prompt 10', nearStart: true);
      await settle();
      view();
      host.fails = true;
      await settle();
      expect(rowsOf(view()), turns(10, 15));
      host.fails = false;
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await catchUp();
      expect(rowsOf(view()), turns(10, 13));
    });

    for (final (what, turn, shown) in [
      ('opens a prompt that is still there', 20, turns(20, 25)),
      ('does not open a prompt that is gone', 32, turns(35, 40)),
    ]) {
      test('$what before the chat hears of it', () async {
        start();
        view();
        await settle();
        host
          ..rewind(turns: 30)
          ..addTurn();
        await open(turn);
        expect(rowsOf(view()), shown);
      });
    }

    for (final (what, turnsLeft, opened) in [
      ('opens a prompt that it leaves', 37, true),
      ('does not open a prompt that it removed', 8, false),
    ]) {
      test('$what while that is on its way', () async {
        start();
        view();
        await settle();
        final gate = host.gate = Completer<void>();
        final opening = open(10);
        await settle();
        host.gate = null;
        if (turnsLeft > 35) {
          FakeHistoryHost.apply(live, host.rewind(turns: turnsLeft));
        } else {
          await host.rewindLive(live, turns: turnsLeft);
        }
        // The chat hears of it before the prompt is here.
        session = FakeHistoryHost.session(live.snapshot());
        view();
        gate.complete();
        await opening;
        expect(rowsOf(view()), opened ? turns(10, 15) : turns(3, 8));
        expect(view().opened, opened ? isNotNull : isNull);
      });
    }

    test('does not open a prompt that the reader gave up meanwhile', () async {
      start();
      view();
      await settle();
      final gate = host.gate = Completer<void>();
      final opening = open(10);
      await settle();
      FakeHistoryHost.apply(live, host.rewind(turns: 37));
      session = FakeHistoryHost.session(live.snapshot());
      view();
      history.cancelOpen();
      gate.complete();
      await opening;
      expect(rowsOf(view()), turns(35, 37));
      expect(view().opened, isNull);
    });

    test('is followed across the gap it leaves', () async {
      start();
      view();
      await settle();
      await open(10);
      reads('Prompt 10');
      host.rewind(turns: 15);
      for (var turn = 0; turn < 3; turn++) {
        host.addTurn();
      }
      live = host.live(turns: 3);
      session = FakeHistoryHost.session(live.snapshot());
      await catchUp();
      expect(rowsOf(view()), turns(10, 15));
      await readOn();
      expect(rowsOf(view()), turns(10, 18));
      expect(history.isDetached, isFalse);
    });

    test('starts anew where the bridge does not say what is left', () async {
      start(sendsRewinds: false);
      view();
      await settle();
      await open(10);
      reads('Prompt 10');
      await rewindTo(37, isInSight: true);
      expect(history.isDetached, isFalse);
      expect(rowsOf(view()), turns(35, 37));
      expect(dotsOf(view()), allPrompts(37));
      await open(10);
      expect(rowsOf(view()), turns(10, 15));
    });
  });

  group('the place in older history', () {
    test('stays when the chat is built anew', () async {
      start();
      view();
      await settle();
      reads('Prompt 35', nearStart: true);
      await settle();
      reads('Prompt 31');
      live = host.live(turns: 3);
      session = FakeHistoryHost.session(live.snapshot());
      await catchUp();
      expect(rowsOf(view()), turns(30, 35));
      expect(dotsOf(view()), allPrompts(40));
      await readOn();
      expect(rowsOf(view()), turns(30, 40));
    });

    test('stays however much came meanwhile', () async {
      start(liveMaxEntries: 15);
      view();
      await settle();
      reads('Prompt 35', nearStart: true);
      await settle();
      reads('Prompt 31');
      expect(history.isDetached, isFalse);
      // All that the live timeline had is gone from it at once.
      for (var turn = 0; turn < 12; turn++) {
        FakeHistoryHost.apply(live, host.addTurn());
      }
      session = FakeHistoryHost.session(live.snapshot());
      await catchUp();
      expect(rowsOf(view()), turns(30, 35));
      expect(dotsOf(view()), allPrompts(52));
      await readOn();
      expect(rowsOf(view()), turns(30, 52));
    });

    test('lets go of the live messages from before the pages', () async {
      start();
      view();
      final before = WeakReference(session);
      await settle();
      reads(rowsOf(view()).first, nearStart: true);
      await settle();
      liveTurn();
      expect(rowsOf(view()), turns(30, 41));
      history.rest(anchorRow: view().entries.first.id);
      expect(history.isDetached, isFalse);
      await _collectGarbage();
      expect(before.target, isNull);
      expect(rowsOf(view()), turns(30, 41));
    });

    test('asks for nothing more for a prompt that was on its way', () async {
      start();
      view();
      await settle();
      reads(rowsOf(view()).first, nearStart: true);
      await settle();
      final gate = host.gate = Completer<void>();
      final opening = open(10);
      await settle();
      history.rest(anchorRow: view().entries.first.id);
      final asked = host.requests.length;
      final size = history.restedSize;
      gate.complete();
      await opening;
      await settle();
      expect(host.requests, hasLength(asked));
      expect(history.restedSize, size);
    });

    test('is kept with only the pages around it', () async {
      start(turns: 200);
      view();
      await settle();
      history.rest();
      final prompts = history.restedSize;
      view();
      await settle();
      reads('Prompt 195', nearStart: true);
      await settle();
      for (var page = 0; page < 25; page++) {
        reads(rowsOf(view()).first, nearStart: true);
        await settle();
      }
      expect(rowsOf(view()), turns(65, 200));
      final before = history.view(session).session.timeline;
      final anchor = view().entries.firstWhere(
        (row) => describe(row) == 'Prompt 98',
      );
      reads('Tool 100');
      history.rest(anchorRow: anchor.id);
      final rows = rowsOf(view());
      expect(rows, turns(80, 115));
      expect(history.isDetached, isTrue);
      expect(
        history.restedSize - prompts,
        lessThan(domain.approximateTimelineBytes(before) ~/ 3),
      );
      expect(dotsOf(view()), allPrompts(200));

      // It goes on both ways from there.
      reads(rows.first, nearStart: true);
      await catchUp();
      reads(rowsOf(view()).last, nearEnd: true);
      await catchUp();
      expect(rowsOf(view()), turns(75, 120));
    });

    test('is kept with the live messages next to it', () async {
      start();
      view();
      await settle();
      reads('Prompt 35', nearStart: true);
      await settle();
      reads('Prompt 34');
      history.rest();
      expect(rowsOf(view()), turns(30, 40));
      expect(history.isDetached, isFalse);
    });
  });

  group('a chat that leaves the screen', () {
    /// The reader is at turn 31, on a page that ends where the live timeline
    /// starts.
    Future<void> readBack({int turns = 40, String row = 'Prompt 31'}) async {
      start(turns: turns);
      view();
      await settle();
      reads('Prompt 35', nearStart: true);
      await settle();
      reads(row);
    }

    test('does not get what was on its way', () async {
      await readBack();
      final answers = host.gate = Completer<void>();
      reads('Prompt 31', nearStart: true);
      final opening = open(3);
      await settle();
      history.rest();
      final size = history.restedSize;
      answers.complete();
      host.gate = null;
      await opening;
      await settle();
      expect(rowsOf(view()), turns(30, 40));
      expect(history.restedSize, size);

      // It asks anew once it is back.
      await catchUp();
      reads('Prompt 31', nearStart: true);
      await catchUp();
      expect(rowsOf(view()), turns(25, 40));
      await open(3);
      expect(rowsOf(view()).first, 'Prompt 3');
    });

    test('lets go of the live timeline that is not next to it', () async {
      await readBack();
      await open(3);
      final page = view().entries.first.id;
      history
        ..show(firstRow: page, lastRow: page, nearStart: false, nearEnd: false)
        ..rest();
      final size = history.restedSize;

      // However long the rest of the conversation is.
      FakeHistoryHost.apply(live, [
        {
          'sessionUpdate': 'agent_message_chunk',
          'messageId': 'long',
          'content': {'type': 'text', 'text': 'x' * 100000},
        },
      ]);
      session = FakeHistoryHost.session(live.snapshot());
      expect(rowsOf(view()).first, 'Prompt 3');
      history.rest();
      expect(history.restedSize, size);
    });

    test('counts the live timeline that is next to it', () async {
      await readBack(row: 'Prompt 34');
      history.rest();
      final size = history.restedSize;
      FakeHistoryHost.apply(live, [
        {
          'sessionUpdate': 'agent_message_chunk',
          'messageId': 'long',
          'content': {'type': 'text', 'text': 'x' * 100000},
        },
      ]);
      session = FakeHistoryHost.session(live.snapshot());
      view();
      history.rest();
      expect(history.isDetached, isFalse);
      expect(history.restedSize, greaterThan(size + 100000));
    });

    test('lists every prompt that came and went meanwhile', () async {
      start(liveMaxEntries: 15);
      view();
      await settle();
      history.rest();
      // More than the live timeline holds.
      for (var turn = 0; turn < 12; turn++) {
        FakeHistoryHost.apply(live, host.addTurn());
      }
      session = FakeHistoryHost.session(live.snapshot());
      await catchUp();
      expect(dotsOf(view()), allPrompts(52));
    });

    test('counts the list of prompts', () async {
      final sizes = <int>[];
      for (final turns in [40, 240]) {
        start(turns: turns);
        view();
        await settle();
        history.rest();
        sizes.add(history.restedSize);
      }
      expect(sizes.last - sizes.first, greaterThan(200 * 'Prompt 1'.length));
    });

    for (final (what, isDetached) in [
      ('on an older page', true),
      ('at the newest messages', false),
    ]) {
      test('notices a new copy and a rewind $what', () async {
        for (final isCopy in [true, false]) {
          start(hasCursors: true);
          view();
          await settle();
          if (isDetached) {
            await open(10);
            reads('Prompt 11');
          } else {
            reads('Answer 39');
          }
          final lost = history.lostPlaces;
          history.rest();
          if (isCopy) {
            live = host.live(turns: 3);
          } else {
            FakeHistoryHost.apply(live, host.rewind(turns: 38));
          }
          session = FakeHistoryHost.session(live.snapshot());
          await catchUp();
          if (isDetached) {
            expect(rowsOf(view()), turns(10, 15));
            expect(history.lostPlaces, lost);
            await readOn();
            expect(rowsOf(view()), turns(10, isCopy ? 40 : 38));
          } else {
            expect(rowsOf(view()), isCopy ? turns(37, 40) : turns(35, 38));
            // Messages that are gone cannot be gone back to.
            expect(history.lostPlaces, isCopy ? lost : lost + 1);
          }
          expect(dotsOf(view()), allPrompts(isCopy ? 40 : 38));
        }
      });
    }
  });

  group('the chats that are not on screen', () {
    late List<AcpSessionState> chats;
    late _Manager manager;

    /// Reads turn 10 of each chat in [histories], one after the other.
    Future<void> readAll(AcpChatHistories histories) async {
      for (final chat in chats) {
        final shown = histories.of(chat.key);
        void listen() {}
        shown
          ..addListener(listen)
          ..view(chat);
        await settle();
        await shown.open(shown.view(chat).earlierPrompts[10]);
        final top = shown.view(chat).entries.first.id;
        shown
          ..show(firstRow: top, lastRow: top, nearStart: false, nearEnd: false)
          ..removeListener(listen);
        histories.leave(chat.key);
      }
    }

    /// Which chats still show turn 10.
    List<int> kept(AcpChatHistories histories) => [
      for (final (place, chat) in chats.indexed)
        if (describe(histories.of(chat.key).view(chat).entries.first) ==
            'Prompt 10')
          place,
    ];

    setUp(() {
      start();
      chats = [
        for (var chat = 0; chat < 20; chat++)
          session.copyWith(
            key: AcpSessionKey.of(
              hostId: 1,
              providerId: 'claude',
              bridgeId: 'bridge-$chat',
              acpSessionId: FakeHistoryHost.sessionId,
            ),
          ),
      ];
      manager = _Manager(host, sessions: chats);
      addTearDown(manager.dispose);
    });

    test('all keep their place', () async {
      final histories = AcpChatHistories(manager);
      addTearDown(histories.dispose);
      await readAll(histories);
      expect(kept(histories), [for (var chat = 0; chat < 20; chat++) chat]);
    });

    test('give up the one viewed longest ago for room', () async {
      await readAll(AcpChatHistories(manager));
      final one = AcpChatHistories(manager);
      addTearDown(one.dispose);
      chats = chats.take(1).toList();
      await readAll(one);
      final size = one.of(chats.single.key).restedSize;
      expect(size, greaterThan(0));

      chats = manager.state.sessions.toList();
      final histories = AcpChatHistories(manager, maxHiddenBytes: size * 3);
      addTearDown(histories.dispose);
      await readAll(histories);
      expect(kept(histories), [17, 18, 19]);
    });

    test('leave their room once their session is gone', () async {
      final histories = AcpChatHistories(manager);
      await readAll(histories);
      final size = histories.of(chats.first.key).restedSize;
      histories.dispose();

      final few = AcpChatHistories(manager, maxHiddenBytes: size * 3);
      addTearDown(few.dispose);
      chats = chats.take(3).toList();
      await readAll(few);
      manager.emit(AcpSessionManagerState(sessions: chats.sublist(0, 2)));
      // The one viewed last has no session any more.
      final gone = few.of(chats.last.key);
      final more = chats.first.copyWith(
        key: AcpSessionKey.of(
          hostId: 1,
          providerId: 'claude',
          bridgeId: 'another',
          acpSessionId: FakeHistoryHost.sessionId,
        ),
      );
      manager.emit(AcpSessionManagerState(sessions: [...chats.take(2), more]));
      final before = chats;
      chats = [more];
      await readAll(few);
      chats = before;
      expect(kept(few), containsAll([0, 1]));
      expect(few.of(chats.last.key), isNot(same(gone)));
    });

    test('are forgotten with their session', () async {
      final histories = AcpChatHistories(manager);
      addTearDown(histories.dispose);
      await readAll(histories);
      manager.emit(AcpSessionManagerState(sessions: chats.sublist(1)));
      final gone = histories.of(chats.first.key);
      histories
        ..of(chats.last.key)
        ..leave(chats.last.key);
      expect(histories.of(chats.first.key), isNot(same(gone)));
    });
  });

  group('prompts of older pages', () {
    Map<String, String> edits() => {
      for (final MapEntry(:key, :value) in acpRewindCursors(
        view().session.timeline,
        goesOn: view().hasLater,
      ).entries)
        describe(view().entries.firstWhere((row) => row.id == key)): value,
    };

    test('can be edited and forked from', () async {
      start(hasCursors: true);
      view();
      await settle();
      expect(edits().keys, [
        for (var turn = 36; turn < 40; turn++) 'Prompt $turn',
      ]);
      await open(10);
      // The first one's cursor names the message before it.
      expect(edits(), {
        for (var turn = 11; turn < 15; turn++)
          'Prompt $turn': FakeHistoryHost.cursorOf(turn),
      });
      expect(acpForkPoints(view().session.timeline), hasLength(5));

      reads('Prompt 10', nearStart: true);
      await settle();
      await readOn();
      expect(edits().keys, [
        for (var turn = 6; turn < 40; turn++) 'Prompt $turn',
      ]);
    });

    test('follow what the agent says of them later', () async {
      start(hasCursors: true);
      view();
      await settle();
      await open(10);
      comes([
        {
          'sessionUpdate': 'cursor_update',
          'cursorId': FakeHistoryHost.cursorOf(12),
          'capabilities': {'fork': <String, Object?>{}},
        },
      ]);
      expect(edits().keys, ['Prompt 11', 'Prompt 13', 'Prompt 14']);
      expect(acpForkPoints(view().session.timeline), hasLength(5));
    });
  });

  test('a prompt that came while the host answered is not mixed up', () async {
    start();
    final gate = host.gate = Completer<void>();
    view();
    liveTurn();
    view();
    host.gate = null;
    gate.complete();
    await settle();
    expect(dotsOf(view()), allPrompts(41));

    await open(18);
    view();
    await settle();
    expect(dotsOf(view()), allPrompts(41));
    for (final turn in [39, 40]) {
      await open(turn);
      expect(history.isDetached, isFalse);
      final opened = view().opened!.entryId;
      expect(
        describe(view().entries.firstWhere((row) => row.id == opened)),
        'Prompt $turn',
      );
      await open(18);
    }
  });

  test('opens the right prompt while a newer one is on its way', () async {
    start();
    final gate = host.gate = Completer<void>();
    view();
    liveTurn();
    view();
    gate.complete();
    await settle();
    await open(18);
    // The new list has not come yet, and the old one ends with this prompt.
    host.gate = Completer<void>();
    final last = view().laterPrompts.last;
    expect(last.text, 'Prompt 39');
    await history.open(last);
    final opened = view().opened!.entryId;
    expect(
      describe(view().entries.firstWhere((row) => row.id == opened)),
      'Prompt 39',
    );
  });

  test('starts anew when the chat was built anew', () async {
    start();
    view();
    await settle();
    reads('Prompt 35', nearStart: true);
    await settle();
    live = host.live(turns: 8);
    session = FakeHistoryHost.session(live.snapshot());
    expect(rowsOf(view()), turns(32, 40));
    await settle();
    reads('Prompt 32', nearStart: true);
    await settle();
    expect(rowsOf(view()), turns(27, 40));
  });

  test('shows a late update of a tool call where the call is', () async {
    start();
    view();
    await settle();
    reads('Prompt 35', nearStart: true);
    await settle();
    FakeHistoryHost.apply(live, [
      {
        'sessionUpdate': 'tool_call',
        'toolCallId': 'tool-31',
        'title': 'Tool 31, again',
        'status': 'completed',
      },
    ]);
    session = FakeHistoryHost.session(live.snapshot());
    expect(rowsOf(view()), [
      for (final row in turns(30, 40))
        if (row == 'Tool 31') '$row, again' else row,
    ]);
  });

  group('a subagent whose work is longer than a page', () {
    const answers = 40;

    void startLongSubagent() => start(
      turns: 20,
      then: (host) {
        host.addSubagent(title: 'Scout', answer: 'Found 0');
        for (var answer = 1; answer < answers; answer++) {
          host.addSubagentAnswer(title: 'Scout', answer: 'Found $answer');
        }
        for (var turn = 0; turn < 8; turn++) {
          host.addTurn();
        }
      },
    );

    Iterable<AcpSubagentTranscriptEntry> subagents() =>
        view().entries.whereType<AcpSubagentTranscriptEntry>();

    test(
      'a continued message keeps its live place until the launch loads',
      () async {
        startLongSubagent();
        view();
        await settle();
        final [update] = host.addSubagentAnswer(
          title: 'Scout',
          answer: 'Found 39',
        );
        comes([
          {
            ...update,
            'content': {'type': 'text', 'text': ' more'},
          },
        ]);
        liveTurn();

        final tail = rowsOf(view());
        expect(tail, [
          ...turns(23, 28),
          'AcpSubagentTranscriptEntry',
          ...turns(28, 29),
        ]);
        // The next page holds the start of this message but not the launch.
        reads(tail.first, nearStart: true);
        await settle();
        expect(rowsOf(view()), [...turns(20, 23), ...tail]);
        expect(describe(subagents().single.entries.single), 'Found 39 more');

        for (var asked = 0; asked < 20 && view().hasEarlier; asked++) {
          reads(rowsOf(view()).first, nearStart: true);
          await settle();
        }
        final scout = subagents().single;
        expect(view().entries.indexOf(scout), turns(0, 20).length);
        expect(scout.entries, hasLength(answers));
        expect(describe(scout.entries.last), 'Found 39 more');
      },
    );

    test(
      'the oldest partial page keeps live updates and page-only output',
      () async {
        start(
          turns: 10,
          then: (host) {
            host
              ..addSubagentAnswer(title: 'Scout', answer: 'Started')
              ..addSubagentAnswer(title: 'Other', answer: 'Only in history')
              ..complete = false;
            for (var i = 0; i < 5; i++) {
              host.addTurn();
            }
          },
        );
        view();
        await settle();
        final [update] = host.addSubagentAnswer(
          title: 'Scout',
          answer: 'Started',
        );
        comes([
          {
            ...update,
            'content': {'type': 'text', 'text': ' and finished'},
          },
        ]);
        liveTurn();
        for (var asked = 0; asked < 10 && view().hasEarlier; asked++) {
          reads(rowsOf(view()).first, nearStart: true);
          await settle();
        }
        expect(view().needsAgent, isTrue);
        final agents = subagents().toList();
        expect(agents.map((agent) => agent.sessionId), ['Other', 'Scout']);
        expect(describe(agents.first.entries.single), 'Only in history');
        expect(describe(agents.last.entries.single), 'Started and finished');
        expect(view().entries.indexOf(agents.last), turns(0, 15).length + 1);
      },
    );

    test(
      'loading history keeps child output before the first live prompt',
      () async {
        start(
          turns: 20,
          liveTurns: 6,
          liveMaxEntries: 16,
          then: (host) {
            host.addSubagentAnswer(title: 'Scout', answer: 'Visible');
            for (var i = 0; i < 5; i++) {
              host.addTurn();
            }
          },
        );
        expect(describe(subagents().single.entries.single), 'Visible');
        await settle();
        reads('Prompt 20', nearStart: true);
        await settle();
        expect(describe(subagents().single.entries.single), 'Visible');
        expect(rowsOf(view()).where((row) => row == 'Prompt 20'), hasLength(1));
        liveTurn();
        expect(describe(subagents().single.entries.single), 'Visible');
        expect(rowsOf(view()).last, 'Answer 25');
      },
    );

    test(
      'a full live buffer keeps the order of rows overlapping a page',
      () async {
        start(
          turns: 20,
          liveTurns: 68,
          liveMaxEntries: 202,
          then: (host) {
            host.addSubagentAnswer(title: 'Scout', answer: 'Visible');
            for (var i = 0; i < 67; i++) {
              host.addTurn();
            }
          },
        );
        // The anchor skips the first ten live rows to survive a trim.
        final tail = rowsOf(view());
        expect(tail.first, 'AcpSubagentTranscriptEntry');
        await settle();
        reads('Prompt 20', nearStart: true);
        await settle();
        expect(rowsOf(view()), hasLength(greaterThan(tail.length)));
        for (var i = 0; i < 6; i++) {
          if (i > 0) liveTurn();
          final rows = rowsOf(view());
          expect(rows.skip(rows.indexOf(tail.first)), [
            ...tail,
            ...turns(87, 87 + i),
          ]);
        }
      },
    );

    test('a restarted child message stays after a shared main reply', () async {
      start(
        turns: 20,
        liveTurns: 68,
        liveMaxEntries: 203,
        then: (host) {
          host
            ..addSubagentAnswer(title: 'Scout', answer: 'Part')
            ..addTurn()
            ..addSubagentAnswer(title: 'Scout', answer: 'Part');
          for (var i = 0; i < 67; i++) {
            host.addTurn();
          }
        },
      );
      final tail = rowsOf(view());
      expect(tail.take(2), ['Answer 20', 'AcpSubagentTranscriptEntry']);
      await settle();
      reads('Answer 20', nearStart: true);
      await settle();
      for (var i = 0; i < 5; i++) {
        if (i > 0) liveTurn();
        final rows = rowsOf(view());
        expect(rows.skip(rows.indexOf(tail.first)).take(2), tail.take(2));
        expect(subagents(), hasLength(1));
      }
    });

    test(
      'an overlap keeps a local answer before the next child reply',
      () async {
        start();
        live = domain.AcpTimelineBuilder()
          ..appendQuestionResponse([
            (question: 'Where?', answer: 'Here', note: null),
          ], childSessionId: 'Scout');
        comes([
          ...host.addSubagentAnswer(title: 'Scout', answer: 'Understood'),
          ...host.addTurn(),
        ]);
        view();
        await settle();
        reads('Prompt 40', nearStart: true);
        await settle();
        final scout = subagents().single;
        final window = history.subagent(scout.launchToolCallId)!;
        for (final agent in [scout, window(session)!]) {
          expect(agent.entries, [
            isA<AcpQuestionResponseEntry>(),
            isA<AcpAssistantMessageEntry>(),
          ]);
        }
      },
    );

    test('a local child answer stays above an anonymous main reply', () async {
      const reply = {
        'sessionUpdate': 'agent_message_chunk',
        'content': {'type': 'text', 'text': 'Main reply without an id'},
      };
      start(then: (host) => host.replaceUpdate(119, reply));
      live = domain.AcpTimelineBuilder()
        ..appendQuestionResponse([
          (question: 'Where?', answer: 'Here', note: null),
        ], childSessionId: 'Scout');
      comes([reply, ...host.addTurn()]);
      final tail = rowsOf(view());
      await settle();
      reads('Prompt 40', nearStart: true);
      await settle();
      final rows = rowsOf(view());
      expect(rows.skip(rows.length - tail.length), tail);
    });

    test(
      'a late completion leaves the newest child reply last in its window',
      () async {
        const tool = {
          '_child': 'Scout',
          'sessionUpdate': 'tool_call',
          'toolCallId': 'inspect',
          'title': 'Inspect',
          'status': 'in_progress',
        };
        start(
          turns: 10,
          then: (host) {
            host
              ..replaceUpdate(29, tool)
              ..addSubagentAnswer(title: 'Scout', answer: 'Archived');
            for (var i = 0; i < 5; i++) {
              host.addTurn();
            }
          },
        );
        view();
        await settle();
        reads('Prompt 10', nearStart: true);
        await settle();
        comes([
          ...host.addSubagentAnswer(title: 'Scout', answer: 'Newest'),
          {...tool, 'status': 'completed'},
        ]);
        final window = history.subagent(domain.acpChildGroup('Scout'))!;
        final entries = window(session)!.entries;
        expect(entries.map(describe), ['Inspect', 'Archived', 'Newest']);
        expect(
          (entries.first as AcpToolCallEntry).toolCall.status,
          AcpToolStatus.completed,
        );
      },
    );

    test('history inside a nested worker holds its launch in place', () async {
      const launch = {
        'sessionUpdate': 'tool_call',
        'toolCallId': 'nested',
        'title': 'Nested worker',
        '_meta': {'parentToolCallId': 'outer', 'subagent': true},
      };
      start(
        turns: 8,
        then: (host) {
          host
            ..complete = false
            ..replaceUpdate(3, launch)
            ..replaceUpdate(4, {
              'sessionUpdate': 'agent_message_chunk',
              'messageId': 'child',
              'content': {'type': 'text', 'text': 'In history'},
              '_meta': {'parentToolCallId': 'nested'},
            });
        },
      );
      view();
      await settle();
      comes([
        {...launch, 'status': 'completed'},
      ]);
      reads('Prompt 3', nearStart: true);
      await settle();
      expect(view().needsAgent, isTrue);
      final outer = subagents().single;
      expect(view().entries.indexOf(outer), 3);
      final worker = outer.entries.single as AcpSubagentTranscriptEntry;
      expect(describe(worker.entries.single), 'In history');
    });

    test('is shown where it started, with all of its work', () async {
      startLongSubagent();
      view();
      await settle();
      for (var asked = 0; asked < 20 && view().hasEarlier; asked++) {
        // Never a row of its own while its start is not here.
        final started = subagents().isNotEmpty;
        expect(
          rowsOf(view()).last,
          'Answer 27',
          reason: 'after $asked pages, started: $started',
        );
        final first = view().entries.first.id;
        history.show(
          firstRow: first,
          lastRow: first,
          nearStart: true,
          nearEnd: false,
        );
        await settle();
      }
      expect(view().hasEarlier, isFalse);
      final scout = subagents().single;
      expect(
        [for (final entry in scout.entries) describe(entry)],
        [for (var answer = 0; answer < answers; answer++) 'Found $answer'],
      );
      final rows = view().entries;
      expect(describe(rows[rows.indexOf(scout) - 1]), 'Answer 19');
      expect(describe(rows[rows.indexOf(scout) + 1]), 'Prompt 20');
    });

    test('has the rest of its work once the reader goes on', () async {
      startLongSubagent();
      view();
      await settle();
      await open(18);
      expect(subagents().single.entries.length, lessThan(answers));
      for (var asked = 0; asked < 20 && view().hasLater; asked++) {
        final last = view().entries.last.id;
        history.show(
          firstRow: last,
          lastRow: last,
          nearStart: false,
          nearEnd: true,
        );
        await settle();
      }
      expect(view().hasLater, isFalse);
      expect(subagents().single.entries, hasLength(answers));
    });
  });

  group('what goes on after the live timeline dropped its start', () {
    // The pages have the start, and the live timeline what comes now.
    Future<void> startWithPages({
      void Function(FakeHistoryHost host)? inSubagent,
    }) async {
      start(
        turns: 20,
        then: (host) {
          host.addSubagent(title: 'Scout', answer: 'Found 0');
          inSubagent?.call(host);
          for (var turn = 0; turn < 8; turn++) {
            host.addTurn();
          }
        },
      );
      view();
      await settle();
      for (var asked = 0; asked < 20 && view().hasEarlier; asked++) {
        reads(rowsOf(view()).first, nearStart: true);
        await settle();
      }
      expect(view().hasEarlier, isFalse);
    }

    List<String> foundBy(AcpSubagentTranscriptEntry agent) => [
      for (final entry in agent.entries) describe(entry),
    ];

    test('is all of a message of a subagent', () async {
      await startWithPages();
      final scout = view().entries
          .whereType<AcpSubagentTranscriptEntry>()
          .single;
      final follows = history.subagent(scout.launchToolCallId)!;
      for (final (more, all) in [
        (' and', 'Found 0 and'),
        (' then 1', 'Found 0 and then 1'),
      ]) {
        final [update] = host.addSubagentAnswer(
          title: 'Scout',
          answer: 'Found 0',
        );
        comes([
          {
            ...update,
            'content': {'type': 'text', 'text': more},
          },
        ]);
        final rows = view().entries.whereType<AcpSubagentTranscriptEntry>();
        expect(foundBy(rows.single), [all]);
        expect(foundBy(follows(session)!), [all]);
      }
    });

    test('is all of the output of a command of a subagent', () async {
      final emoji = utf8.encode('\u{1F600}');
      await startWithPages(
        inSubagent: (host) => host
          ..addSubagentAnswer(title: 'Scout', answer: 'Found 1')
          ..replaceUpdate(61, {
            '_child': 'Scout',
            'sessionUpdate': 'tool_call',
            'toolCallId': 'make',
            'title': 'Make',
            'content': [
              {'type': 'terminal', 'terminalId': 'terminal'},
            ],
          })
          ..replaceUpdate(62, {
            '_child': 'Scout',
            'sessionUpdate': 'terminal_output_chunk',
            'terminalId': 'terminal',
            'data': base64.encode([...utf8.encode('one '), ...emoji.take(2)]),
          }),
      );
      final follows = history.subagent(
        view().entries
            .whereType<AcpSubagentTranscriptEntry>()
            .single
            .launchToolCallId,
      )!;
      comes([
        {
          '_child': 'Scout',
          'sessionUpdate': 'terminal_output_chunk',
          'terminalId': 'terminal',
          'data': base64.encode([...emoji.skip(2), ...utf8.encode(' two')]),
        },
      ]);
      for (final agent in [
        view().entries.whereType<AcpSubagentTranscriptEntry>().single,
        follows(session)!,
      ]) {
        final tool = agent.entries.whereType<AcpToolCallEntry>().single;
        expect(
          tool.toolCall.displayTerminals.single.output,
          'one \u{1F600} two',
        );
      }
    });

    test('is what a tool call has become', () async {
      await startWithPages();
      final before = rowsOf(view());
      comes([
        {
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'tool-19',
          'status': 'failed',
        },
      ]);
      expect(rowsOf(view()), before);
      final tool = view().entries.whereType<AcpToolCallEntry>().singleWhere(
        (row) => describe(row) == 'Tool 19',
      );
      expect(tool.toolCall.status, AcpToolStatus.failed);
    });

    test('is another message when a prompt came between', () async {
      await startWithPages();
      final before = rowsOf(view());
      for (final (text, answers) in [
        ('Another', ['Another']),
        (' answer', ['Another answer']),
      ]) {
        comes([
          if (text == 'Another')
            {
              'sessionUpdate': 'user_message_chunk',
              'content': {'type': 'text', 'text': 'Again'},
            },
          {
            'sessionUpdate': 'agent_message_chunk',
            'messageId': 'answer-19',
            'content': {'type': 'text', 'text': text},
          },
        ]);
        expect(rowsOf(view()), [...before, 'Again', ...answers]);
      }
    });

    test('is the message after the last prompt that has its ID', () async {
      start(liveMaxEntries: 12);
      view();
      await settle();
      reads(rowsOf(view()).first, nearStart: true);
      await settle();
      expect(rowsOf(view()), contains('Answer 33'));
      Map<String, Object?> says(String text) => {
        'sessionUpdate': 'agent_message_chunk',
        'messageId': 'answer-33',
        'content': {'type': 'text', 'text': text},
      };
      comes([
        {
          'sessionUpdate': 'user_message_chunk',
          'content': {'type': 'text', 'text': 'Again'},
        },
        says('Another'),
      ]);
      for (var tool = 0; tool < 14; tool++) {
        view();
        comes([
          {
            'sessionUpdate': 'tool_call',
            'toolCallId': 'since-$tool',
            'title': 'Since $tool',
          },
        ]);
      }
      final before = rowsOf(view());
      expect(before, containsAll(['Answer 33', 'Another']));
      expect(live.snapshot().entries.whereType<domain.AcpMessageEntry>(), []);
      comes([says(' answer')]);
      expect(rowsOf(view()), [
        for (final row in before)
          if (row == 'Another') 'Another answer' else row,
      ]);
    });

    test('is all of the output of a terminal', () async {
      Map<String, Object?> prints(String text) => {
        'sessionUpdate': 'terminal_output_chunk',
        'terminalId': 'terminal',
        'data': base64.encode(utf8.encode(text)),
      };
      start(
        then: (host) => host.replaceUpdate(4, {
          'sessionUpdate': 'terminal_update',
          'terminalId': 'terminal',
          'command': 'make',
          'output': {'data': base64.encode(utf8.encode('one, '))},
        }),
      );
      view();
      await settle();
      await open(0);
      comes([prints('two')]);
      final terminal = view().session.timeline.terminals.values.single;
      expect((terminal.command, terminal.output), ('make', 'one, two'));
    });

    test(
      'is all of the output of a terminal that goes on over pages',
      () async {
        final emoji = utf8.encode('\u{1F600}');
        Map<String, Object?> prints(List<int> bytes) => {
          'sessionUpdate': 'terminal_output_chunk',
          'terminalId': 'terminal',
          'data': base64.encode(bytes),
        };
        // Two pages and the live messages each have a part, cut inside of a
        // character.
        start(
          then: (host) => host
            ..replaceUpdate(76, {
              'sessionUpdate': 'terminal_update',
              'terminalId': 'terminal',
              'command': 'make',
              'output': {
                'data': base64.encode([
                  ...utf8.encode('one '),
                  ...emoji.take(1),
                ]),
              },
            })
            ..replaceUpdate(94, prints([...emoji.skip(1), ...emoji.take(3)])),
        );
        view();
        await settle();
        comes([
          prints([...emoji.skip(3), ...utf8.encode(' two')]),
        ]);
        for (var page = 0; page < 2; page++) {
          reads(rowsOf(view()).first, nearStart: true);
          await settle();
        }
        final terminal = view().session.timeline.terminals.values.single;
        expect(
          (terminal.command, terminal.output),
          ('make', 'one \u{1F600}\u{1F600} two'),
        );
      },
    );

    test('counts output that it put together from pages', () async {
      Map<String, Object?> prints(String text) => {
        'sessionUpdate': 'terminal_output_chunk',
        'terminalId': 'terminal',
        'data': base64.encode(utf8.encode(text)),
      };
      start(
        then: (host) => host
          ..replaceUpdate(76, prints('a' * 10000))
          ..replaceUpdate(94, prints('b' * 10000)),
      );
      view();
      await settle();
      reads(rowsOf(view()).first, nearStart: true);
      await settle();
      history.rest();
      final onePage = history.restedSize;
      expect(onePage, inInclusiveRange(10000, 19999));
      view();
      reads(rowsOf(view()).first, nearStart: true);
      await catchUp();
      history.rest();
      expect(
        view().session.timeline.terminals.values.single.output,
        hasLength(20000),
      );
      // Each page has its part, and the two have made another.
      expect(history.restedSize - onePage, inInclusiveRange(30000, 39999));
    });

    test('is one row when the start was dropped only now', () async {
      start(liveMaxEntries: 12);
      view();
      await settle();
      reads(rowsOf(view()).first, nearStart: true);
      await settle();
      comes([
        {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'long',
          'title': 'Long',
          'status': 'in_progress',
        },
      ]);
      for (var turn = 0; turn < 5; turn++) {
        view();
        liveTurn();
      }
      final before = rowsOf(view());
      expect(before, contains('Long'));
      expect(
        live.snapshot().entries.whereType<domain.AcpToolCallEntry>().map(
          (entry) => entry.title,
        ),
        isNot(contains('Long')),
      );
      comes([
        {
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'long',
          'status': 'completed',
        },
      ]);
      expect(rowsOf(view()), before);
      final tool = view().entries.whereType<AcpToolCallEntry>().singleWhere(
        (row) => describe(row) == 'Long',
      );
      expect(tool.toolCall.status, AcpToolStatus.completed);
    });
  });

  test('goes to the first message left when a prompt is gone', () async {
    start();
    view();
    await settle();
    host.drop(turns: 12);
    expect(dotsOf(view()), allPrompts(40));
    await open(3);
    final opened = view().opened!.entryId;
    expect(opened, view().entries.first.id);
    expect(rowsOf(view()).first, 'Prompt 12');
    // The dots of what is gone go as well.
    await settle();
    expect(dotsOf(view()), allPrompts(40).sublist(12));
    expect(view().hasEarlier, isFalse);
    expect(view().needsAgent, isTrue);
  });

  test('asks again after a failure', () async {
    start();
    host.fails = true;
    view();
    await settle();
    expect(dotsOf(view()), allPrompts(40).sublist(35));
    host.fails = false;
    final listed = Completer<void>();
    history.addListener(() {
      if (view().earlierPrompts.isNotEmpty && !listed.isCompleted) {
        listed.complete();
      }
    });
    await listed.future.timeout(const Duration(seconds: 5));
    expect(dotsOf(view()), allPrompts(40));

    host.fails = true;
    await open(10);
    expect(rowsOf(view()), turns(35, 40));
  });

  test('stops asking after a few failures until the reader wants it', () async {
    start(retryDelay: Duration.zero);
    view();
    await settle();
    host.fails = true;
    final before = host.requests.length;
    var changes = 0;
    // A chat says where its reader is whenever it is built again.
    void show() {
      changes++;
      reads('Prompt 35', nearStart: true);
    }

    history.addListener(show);
    show();
    for (var i = 0; i < 20; i++) {
      await settle();
    }
    expect(host.requests.length - before, 4);
    expect(changes, lessThan(10));
    expect(view().stopped, isTrue);
    expect(view().hasEarlier, isTrue);

    // A new connection says nothing about the page.
    for (final status in [
      AcpConnectionStatus.reconnecting,
      AcpConnectionStatus.ready,
    ]) {
      session = FakeHistoryHost.session(live.snapshot(), status: status);
      show();
      await settle();
    }
    expect(host.requests.length - before, 4);

    host.fails = false;
    history.askAgain();
    await settle();
    expect(host.requests.length - before, 5);
    expect(view().stopped, isFalse);
    expect(rowsOf(view()).length, greaterThan(turns(35, 40).length));
  });

  test('goes on asking without a connection, and opens a prompt after it '
      'stopped', () async {
    start(retryDelay: Duration.zero);
    view();
    await settle();
    host.fails = true;
    session = FakeHistoryHost.session(
      live.snapshot(),
      status: AcpConnectionStatus.reconnecting,
    );
    final before = host.requests.length;
    for (var i = 0; i < 10; i++) {
      reads('Prompt 35', nearStart: true);
      await settle();
    }
    expect(host.requests.length - before, 10);
    expect(view().stopped, isFalse);

    session = FakeHistoryHost.session(live.snapshot());
    for (var i = 0; i < 10; i++) {
      reads('Prompt 35', nearStart: true);
      await settle();
    }
    expect(host.requests.length - before, 14);
    expect(view().stopped, isTrue);
    host.fails = false;
    await open(10);
    expect(rowsOf(view()), turns(10, 15));
    expect(view().stopped, isFalse);
  });

  test('stops asking for a page however often the prompts come', () async {
    start(retryDelay: Duration.zero);
    view();
    await settle();
    await open(20);
    host.failsPages = true;
    final before = host.requests.length;
    final pages = host.pageRequests.length;
    for (var i = 0; i < 10; i++) {
      liveTurn();
      view();
      await settle();
      reads('Prompt 20', nearStart: true);
      await settle();
    }
    expect(host.pageRequests.length - pages, 4);
    expect(host.requests.length - before, greaterThan(4));
    expect(view().stopped, isTrue);
  });

  for (final anew in [false, true]) {
    test('a page that comes after the last failure lets the chat go on, '
        'unless it was built anew: $anew', () async {
      start(retryDelay: Duration.zero);
      view();
      await settle();
      await open(20);
      final gate = host.gate = Completer<void>();
      reads('Prompt 20', nearEnd: true);
      await settle();
      host.gate = null;
      if (anew) {
        live = host.live(turns: 5);
        session = FakeHistoryHost.session(live.snapshot());
        view();
        await settle();
      }
      host.failsPages = true;
      for (var i = 0; i < 4; i++) {
        reads('Prompt 20', nearStart: true);
        await settle();
      }
      expect(view().stopped, isTrue);

      host.failsPages = false;
      gate.complete();
      await settle();
      expect(view().stopped, anew);
      reads('Prompt 20', nearStart: true);
      await settle();
      expect(rowsOf(view()), anew ? turns(20, 25) : turns(15, 30));
    });
  }

  test('asks at once when the connection is back', () async {
    start(retryDelay: const Duration(hours: 1));
    host.fails = true;
    view();
    await settle();
    session = FakeHistoryHost.session(
      live.snapshot(),
      status: AcpConnectionStatus.reconnecting,
    );
    host.fails = false;
    view();
    await settle();
    expect(host.requests, hasLength(1));
    // Also when the chat was looked at just before.
    view();
    session = FakeHistoryHost.session(live.snapshot());
    view();
    await settle();
    expect(dotsOf(view()), allPrompts(40));
  });

  test('leaves it to the agent where the bridge sends no pages', () async {
    start();
    available = false;
    expect(view().needsAgent, isTrue);
    expect(view().hasEarlier, isFalse);
    await settle();
    expect(host.requests, isEmpty);
  });

  test('leaves what the bridge never had to the agent', () async {
    start(turns: 8);
    host.complete = false;
    view();
    await settle();
    expect(view().needsAgent, isFalse);
    reads('Prompt 3', nearStart: true);
    await settle();
    expect(rowsOf(view()), turns(0, 8));
    expect(view().needsAgent, isTrue);
    expect(view().hasEarlier, isFalse);
  });

  test('asks for nothing where the chat has it all', () async {
    start(turns: 5, earlierMessages: AcpEarlierMessages.none);
    view();
    await settle();
    expect(host.requests, isEmpty);
    expect(view().hasEarlier, isFalse);
  });
}
