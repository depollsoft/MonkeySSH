import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart' as domain;
import 'package:monkeyssh/presentation/controllers/acp_chat_history.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart';
import 'package:monkeyssh/presentation/widgets/acp_message_thread.dart';
import 'package:monkeyssh/presentation/widgets/acp_prompt_rail.dart';

import '../helpers/prompt_rail.dart';
import '../support/fake_history_host.dart';

/// A chat of a conversation that the host keeps, as the chat screen builds it.
class _Chat extends StatefulWidget {
  const _Chat({required this.history, required this.live, super.key});

  final AcpChatHistory history;
  final domain.AcpTimelineBuilder live;

  @override
  State<_Chat> createState() => _ChatState();
}

class _ChatState extends State<_Chat> {
  final scroll = ScrollController();
  final _tracker = AcpTranscriptScrollTracker();
  late AcpSessionState session = FakeHistoryHost.session(
    widget.live.snapshot(),
  );
  bool follow = true;
  late AcpChatHistoryView shown;

  @override
  void initState() {
    super.initState();
    widget.history.addListener(_changed);
  }

  @override
  void dispose() {
    widget.history.removeListener(_changed);
    scroll.dispose();
    super.dispose();
  }

  void _changed() => setState(() {});

  void update() =>
      setState(() => session = FakeHistoryHost.session(widget.live.snapshot()));

  @override
  Widget build(BuildContext context) {
    final view = shown = widget.history.view(session);
    return NotificationListener<ScrollNotification>(
      onNotification: (notification) {
        final following = _tracker.followTailAfter(notification);
        if (following != null) {
          setState(() => follow = following && !widget.history.isDetached);
        }
        return false;
      },
      child: AcpMessageThread(
        controller: scroll,
        entries: view.entries,
        followTail: follow,
        awayFromLatest: !follow,
        onStickyPromptTap: () => setState(() => follow = false),
        onJumpToLatest: () {
          widget.history.showLatest();
          setState(() => follow = true);
        },
        history: AcpThreadHistory(
          earlierPrompts: view.earlierPrompts,
          laterPrompts: view.laterPrompts,
          hasEarlier: view.hasEarlier,
          hasLater: view.hasLater,
          onAskAgain: view.stopped ? widget.history.askAgain : null,
          opened: view.opened,
          onOpenPrompt: widget.history.open,
          onCancelOpen: widget.history.cancelOpen,
          onVisibleRows: widget.history.show,
        ),
      ),
    );
  }
}

void main() {
  late FakeHistoryHost host;
  late AcpChatHistory history;
  late domain.AcpTimelineBuilder live;
  final chat = GlobalKey<_ChatState>();

  Future<void> pumpChat(
    WidgetTester tester, {
    int turns = 60,
    int liveTurns = 6,
    int liveMaxEntries = 2000,
    int maxEntries = 3000,
    bool slow = false,
    void Function(FakeHistoryHost host)? then,
  }) async {
    host = FakeHistoryHost(turns: turns);
    then?.call(host);
    live = host.live(turns: liveTurns, maxEntries: liveMaxEntries);
    history = AcpChatHistory(
      request: !slow
          ? host.request
          : (request) async {
              final answer = await host.request(request);
              // 300 ms there and back, at 1 Mbit/s.
              await Future<void>.delayed(
                Duration(milliseconds: 300 + answer.length ~/ 125),
              );
              // The connection can be gone by then.
              return host.fails ? host.request(request) : answer;
            },
      available: () => true,
      maxEntries: maxEntries,
    );
    addTearDown(history.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: FluttyTheme.dark,
        // Stretching at the ends moves rows without scrolling.
        scrollBehavior: const MaterialScrollBehavior().copyWith(
          overscroll: false,
        ),
        home: MediaQuery(
          data: const MediaQueryData(
            size: Size(400, 600),
            disableAnimations: true,
          ),
          child: Scaffold(
            body: SizedBox(
              width: 400,
              height: 500,
              child: _Chat(key: chat, history: history, live: live),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  ScrollPosition position() => chat.currentState!.scroll.position;

  /// The rows laid out, from the top down, and where each one is.
  Map<String, Rect> rows(WidgetTester tester) {
    // One walk of the tree finds them, where asking for each row of a long
    // chat would walk it once a row.
    final keys = {
      for (final widget in tester.widgetList(
        find.byWidgetPredicate((widget) => widget.key is ValueKey<String>),
      ))
        widget.key,
    };
    return {
      for (final row in chat.currentState!.shown.entries)
        if (keys.contains(ValueKey(row.id)))
          switch (row) {
            AcpUserPromptEntry(:final parts) =>
              (parts.single as AcpTextPart).text,
            AcpAssistantMessageEntry(:final markdown) => markdown,
            AcpToolCallEntry(:final toolCall) => toolCall.title,
            _ => row.id,
          }: tester.getRect(
            find.byKey(ValueKey(row.id)),
          ),
    };
  }

  double topOf(WidgetTester tester, String text) => rows(tester)[text]!.top;

  /// The rows on screen, from the top down.
  List<String> onScreen(WidgetTester tester) {
    final viewport = tester.getRect(find.byType(CustomScrollView));
    return [
      for (final MapEntry(key: text, value: rect) in rows(tester).entries)
        if (rect.bottom > viewport.top + 1 && rect.top < viewport.bottom - 1)
          text,
    ];
  }

  /// Lets go of the rail at [stop].
  void selectStop(WidgetTester tester, int stop) =>
      tester.widget<AcpPromptRail>(find.byType(AcpPromptRail)).onSelected(stop);

  /// Drags the thread by [by], and checks that what the reader sees moves
  /// with the finger and then stays, whatever is loaded meanwhile.
  Future<void> scrollBy(WidgetTester tester, double by) async {
    final before = rows(tester);
    final from = position().pixels;
    await tester.drag(find.byType(CustomScrollView), Offset(0, by));
    await tester.pump();
    final dragged = rows(tester);
    final row = onScreen(tester).firstWhere(before.containsKey);
    // How far the first and last message are is an estimate until they are
    // laid out, so a drag onto them can stop a few pixels off.
    final reachedEnd =
        position().extentBefore < 20 || position().extentAfter < 20;
    if (!reachedEnd) {
      expect(
        dragged[row]!.top - before[row]!.top,
        moreOrLessEquals(by, epsilon: 1),
        reason: 'from $from',
      );
    }
    await tester.pumpAndSettle();
    if (!reachedEnd) {
      expect(
        topOf(tester, row),
        moreOrLessEquals(dragged[row]!.top, epsilon: 1),
      );
    }
    expect(find.textContaining('Loading'), findsNothing);
  }

  testWidgets('loads no more than the reader may soon come to', (tester) async {
    await pumpChat(tester, turns: 200);
    // Those on screen, 80 ahead, and what is left of the last page.
    expect(chat.currentState!.shown.entries.length, inInclusiveRange(80, 110));
    selectStop(tester, 90);
    await tester.pumpAndSettle();
    expect(chat.currentState!.shown.entries.length, inInclusiveRange(160, 210));
    final requests = host.requests.length;
    FakeHistoryHost.apply(live, host.addTurn());
    chat.currentState!.update();
    await tester.pumpAndSettle();
    // Only the list of prompts, which has a new one.
    expect(host.requests.skip(requests).map((it) => it['op']), ['index']);
  });

  testWidgets('scrolling back reaches the first message without a stop', (
    tester,
  ) async {
    await pumpChat(tester);
    for (var drags = 0; position().extentBefore > 1; drags++) {
      expect(drags, lessThan(40));
      await scrollBy(tester, 400);
      expect(promptRailStops(tester).count, 60);
    }
    expect(onScreen(tester).first, 'Prompt 0');
    expect(promptRailStops(tester), (count: 60, current: 0));
    expect(chat.currentState!.shown.entries, hasLength(180));
  });

  testWidgets('scrolls past pages that hold only the work of a subagent', (
    tester,
  ) async {
    await pumpChat(
      tester,
      turns: 30,
      then: (host) {
        host.addSubagent(title: 'Scout', answer: 'Found 0');
        for (var answer = 1; answer < 200; answer++) {
          host.addSubagentAnswer(title: 'Scout', answer: 'Found $answer');
        }
        for (var turn = 0; turn < 30; turn++) {
          host.addTurn();
        }
      },
    );
    expect(onScreen(tester).last, 'Answer 59');
    for (var i = 0; i < 60 && !onScreen(tester).contains('Prompt 0'); i++) {
      await tester.drag(find.byType(AcpMessageThread), const Offset(0, 400));
      await tester.pumpAndSettle();
    }
    expect(onScreen(tester).first, 'Prompt 0');
    expect(
      chat.currentState!.shown.entries
          .whereType<AcpSubagentTranscriptEntry>()
          .single
          .entries,
      hasLength(200),
    );
  });

  testWidgets('a dot goes to a prompt that is not loaded', (tester) async {
    await pumpChat(tester);
    selectStop(tester, 9);
    await tester.pump();
    expect(promptRailStops(tester), (count: 60, current: 9));
    await tester.pumpAndSettle();
    expect(history.isDetached, isTrue);
    expect(onScreen(tester).first, 'Prompt 9');
    expect(topOf(tester, 'Prompt 9'), moreOrLessEquals(0, epsilon: 1));
    expect(promptRailStops(tester), (count: 60, current: 9));

    // What is around it was loaded as well.
    await scrollBy(tester, 200);
    expect(onScreen(tester), containsAll(['Answer 8', 'Prompt 9']));

    // Another one, which is by now.
    selectStop(tester, 12);
    await tester.pumpAndSettle();
    expect(onScreen(tester).first, 'Prompt 12');
    expect(promptRailStops(tester), (count: 60, current: 12));

    // And one back near the end.
    selectStop(tester, 50);
    await tester.pumpAndSettle();
    expect(onScreen(tester).first, 'Prompt 50');
    expect(promptRailStops(tester), (count: 60, current: 50));
  });

  testWidgets('marks the dot chosen until its message is here', (tester) async {
    await pumpChat(tester);
    host.gate = Completer<void>();
    selectStop(tester, 9);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(promptRailStops(tester), (count: 60, current: 9));
    expect(onScreen(tester).last, 'Answer 59');
    host.gate!.complete();
    await tester.pumpAndSettle();
    expect(onScreen(tester).first, 'Prompt 9');

    // One the reader scrolls away from meanwhile is let go.
    host.gate = Completer<void>();
    selectStop(tester, 50);
    await tester.pump();
    expect(promptRailStops(tester).current, 50);
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -200));
    await tester.pump();
    expect(promptRailStops(tester).current, lessThan(12));
    final read = onScreen(tester).first;
    host.gate!.complete();
    await tester.pumpAndSettle();
    expect(onScreen(tester).first, read);
  });

  testWidgets('goes to the dot chosen last, whichever is here first', (
    tester,
  ) async {
    await pumpChat(tester);
    selectStop(tester, 9);
    await tester.pumpAndSettle();
    host.gate = Completer<void>();
    for (final (stop, prompt) in [(12, 'Prompt 12'), (10, 'Prompt 10')]) {
      selectStop(tester, 50);
      await tester.pump();
      expect(promptRailStops(tester).current, 50);
      selectStop(tester, stop);
      await tester.pumpAndSettle();
      expect(onScreen(tester).first, prompt);
      expect(promptRailStops(tester).current, stop);
    }
    host.gate!.complete();
    await tester.pumpAndSettle();
    expect(onScreen(tester).first, 'Prompt 10');
    expect(promptRailStops(tester).current, 10);
  });

  testWidgets('a jump ends at its prompt over a slow connection', (
    tester,
  ) async {
    await pumpChat(tester, turns: 400, liveTurns: 60, slow: true);
    Future<void> wait([int seconds = 4]) async {
      for (var tick = 0; tick < seconds * 20; tick++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    void expectAt(int prompt) {
      expect(onScreen(tester).first, 'Prompt $prompt');
      expect(topOf(tester, 'Prompt $prompt'), moreOrLessEquals(0, epsilon: 1));
      expect(promptRailStops(tester).current, prompt);
    }

    await wait();
    // Not loaded, loaded and far away, and not loaded with another one after
    // it that is.
    selectStop(tester, 100);
    await wait();
    expectAt(100);
    selectStop(tester, 104);
    await wait(1);
    expectAt(104);
    selectStop(tester, 390);
    await wait();
    expectAt(390);
    selectStop(tester, 200);
    await tester.pump(const Duration(milliseconds: 200));
    selectStop(tester, 350);
    await wait();
    expectAt(350);
    selectStop(tester, 395);
    await tester.pump(const Duration(milliseconds: 40));
    selectStop(tester, 30);
    await wait();
    expectAt(30);

    // The connection drops on the way.
    final before = rows(tester);
    selectStop(tester, 250);
    await tester.pump(const Duration(milliseconds: 150));
    host.fails = true;
    await wait();
    expect(rows(tester), before);
    expect(promptRailStops(tester).current, 30);
    host.fails = false;
    selectStop(tester, 250);
    await wait();
    expectAt(250);
  });

  testWidgets('scrolling on from there reaches the newest message', (
    tester,
  ) async {
    await pumpChat(tester);
    selectStop(tester, 3);
    await tester.pumpAndSettle();
    expect(history.isDetached, isTrue);
    for (var drags = 0; position().extentAfter > 1; drags++) {
      expect(drags, lessThan(40));
      await scrollBy(tester, -400);
      expect(promptRailStops(tester).count, 60);
    }
    expect(onScreen(tester).last, 'Answer 59');
    expect(history.isDetached, isFalse);
    expect(chat.currentState!.follow, isTrue);
    expect(promptRailStops(tester), (count: 60, current: 60));
  });

  testWidgets('the end of the rail goes back to the newest message', (
    tester,
  ) async {
    await pumpChat(tester);
    selectStop(tester, 3);
    await tester.pumpAndSettle();
    expect(history.isDetached, isTrue);
    FakeHistoryHost.apply(live, host.addTurn());
    chat.currentState!.update();
    await tester.pumpAndSettle();
    expect(onScreen(tester).first, 'Prompt 3');
    expect(promptRailStops(tester), (count: 61, current: 3));

    await tester.tapAt(latestLine(tester));
    await tester.pumpAndSettle();
    expect(onScreen(tester).last, 'Answer 60');
    expect(promptRailStops(tester), (count: 61, current: 61));
    expect(position().extentAfter, 0);
  });

  testWidgets('the start of the rail is the first message', (tester) async {
    await pumpChat(tester);
    selectStop(tester, 0);
    await tester.pumpAndSettle();
    expect(onScreen(tester).first, 'Prompt 0');
    expect(promptRailStops(tester), (count: 60, current: 0));
    expect(position().extentBefore, 0);
  });

  testWidgets('the reader keeps their place while the agent works', (
    tester,
  ) async {
    // The live timeline is full, so each turn drops one the reader may be at.
    await pumpChat(tester, liveMaxEntries: 18);
    for (var i = 0; i < 3; i++) {
      await scrollBy(tester, 220);
    }
    final readers = onScreen(tester).first;
    final top = topOf(tester, readers);
    for (var turn = 0; turn < 10; turn++) {
      FakeHistoryHost.apply(live, host.addTurn());
      chat.currentState!.update();
      await tester.pumpAndSettle();
      expect(topOf(tester, readers), moreOrLessEquals(top, epsilon: 1));
      expect(promptRailStops(tester).count, 61 + turn);
    }
  });

  testWidgets('a long way back loses no place as the far end goes', (
    tester,
  ) async {
    await pumpChat(tester, turns: 100, maxEntries: 200);
    var detached = false;
    while (position().extentBefore > 1) {
      await scrollBy(tester, 450);
      detached |= history.isDetached;
      // The whole chat has 300.
      expect(chat.currentState!.shown.entries.length, lessThan(250));
      expect(promptRailStops(tester).count, 100);
    }
    expect(detached, isTrue);
    expect(onScreen(tester).first, 'Prompt 0');
    while (position().extentAfter > 1) {
      await scrollBy(tester, -450);
      expect(promptRailStops(tester).count, 100);
    }
    expect(onScreen(tester).last, 'Answer 99');
    expect(history.isDetached, isFalse);
  });

  testWidgets('says why nothing comes', (tester) async {
    await pumpChat(tester);
    host.gate = Completer<void>();
    for (var i = 0; i < 40 && position().extentBefore > 1; i++) {
      await tester.drag(find.byType(CustomScrollView), const Offset(0, 450));
      await tester.pump();
    }
    expect(find.text('Loading earlier messages'), findsOneWidget);
    host.gate!.complete();
    await tester.pumpAndSettle();
    expect(find.text('Loading earlier messages'), findsNothing);
  });

  testWidgets('offers to load again what failed too often', (tester) async {
    await pumpChat(tester);
    host.fails = true;
    for (var i = 0; i < 40 && position().extentBefore > 1; i++) {
      await tester.drag(find.byType(CustomScrollView), const Offset(0, 450));
      await tester.pump();
    }
    expect(find.text('Load earlier messages'), findsNothing);
    await tester.pump(const Duration(seconds: 2));
    await tester.pump(const Duration(seconds: 4));
    await tester.pump(const Duration(seconds: 8));
    await tester.pump();
    final asked = host.requests.length;
    await tester.pump(const Duration(minutes: 10));
    await tester.pump();
    expect(host.requests, hasLength(asked));
    expect(find.text('Loading earlier messages'), findsNothing);

    host.fails = false;
    final first = onScreen(tester).first;
    await tester.tap(find.text('Load earlier messages'));
    await tester.pumpAndSettle();
    expect(find.text('Load earlier messages'), findsNothing);
    expect(host.requests.length, greaterThan(asked));
    expect(onScreen(tester), contains(first));
  });
}
