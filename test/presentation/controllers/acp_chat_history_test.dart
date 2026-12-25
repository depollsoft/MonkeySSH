import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart' as domain;
import 'package:monkeyssh/presentation/controllers/acp_chat_history.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart';

import '../../support/fake_history_host.dart';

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
  var available = true;

  void start({
    int turns = 40,
    int liveTurns = 5,
    int liveMaxEntries = 2000,
    int maxEntries = 3000,
    int maxPagesBytes = 24 * 1024 * 1024,
    Duration retryDelay = const Duration(milliseconds: 5),
    AcpEarlierMessages earlierMessages = AcpEarlierMessages.onHost,
    void Function(FakeHistoryHost host)? then,
  }) {
    host = FakeHistoryHost(turns: turns);
    then?.call(host);
    live = host.live(turns: liveTurns, maxEntries: liveMaxEntries);
    available = true;
    history = AcpChatHistory(
      request: host.request,
      available: () => available,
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
    // The live messages show until the chat has the new conversation.
    expect(history.isDetached, isFalse);
    expect(rowsOf(view()), turns(35, 40));
    view();
    await settle();
    await open(10);
    expect(rowsOf(view()), turns(10, 15));
  });

  for (final turnsLeft in [37, 25]) {
    test('starts anew after a rewind to turn $turnsLeft elsewhere', () async {
      start();
      view();
      await settle();
      await open(10);
      expect(dotsOf(view()), allPrompts(40));
      FakeHistoryHost.apply(live, host.rewind(turns: turnsLeft));
      session = FakeHistoryHost.session(live.snapshot());
      expect(history.isDetached, isTrue);
      expect(view().hasLater, isFalse);
      expect(history.isDetached, isFalse);
      await settle();
      // What the live part has from before a rewind that went further back
      // stays: the chat says so.
      if (turnsLeft == 37) {
        expect(rowsOf(view()), turns(35, 37));
        expect(dotsOf(view()), allPrompts(37));
        await open(10);
        expect(rowsOf(view()), turns(10, 15));
        expect(dotsOf(view()), allPrompts(37));
      }
    });
  }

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
    Future<void> startWithPages() async {
      start(
        turns: 20,
        then: (host) {
          host.addSubagent(title: 'Scout', answer: 'Found 0');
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
