import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart';
import 'package:monkeyssh/presentation/widgets/acp_inline_image.dart';
import 'package:monkeyssh/presentation/widgets/acp_message_thread.dart';
import 'package:monkeyssh/presentation/widgets/acp_prompt_rail.dart';
import 'package:monkeyssh/presentation/widgets/acp_tool_call_group.dart';

import '../support/generated_chat.dart';

/// A thread whose owner follows and stops following as the chat screen does.
class _Chat extends StatefulWidget {
  const _Chat({required this.entries, required this.reduceMotion, super.key});

  final List<AcpTimelineEntry> entries;
  final bool reduceMotion;

  @override
  State<_Chat> createState() => _ChatState();
}

class _ChatState extends State<_Chat> {
  final scroll = ScrollController();
  final _tracker = AcpTranscriptScrollTracker();
  late List<AcpTimelineEntry> entries = widget.entries;
  bool follow = true;
  AcpThreadSearchFocus? focus;
  AcpThreadUnreadDivider? divider;
  int unreadJumpSerial = 0;

  void change(VoidCallback change) => setState(change);

  @override
  void dispose() {
    scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    theme: FluttyTheme.dark,
    // Stretching at the ends moves rows without scrolling.
    scrollBehavior: const MaterialScrollBehavior().copyWith(overscroll: false),
    home: MediaQuery(
      data: MediaQueryData(
        size: const Size(400, 700),
        disableAnimations: widget.reduceMotion,
        supportsAnnounce: true,
      ),
      child: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: 390,
            height: 600,
            child: NotificationListener<ScrollNotification>(
              onNotification: (notification) {
                if (_tracker.followTailAfter(notification)
                    case final following?) {
                  setState(() => follow = following);
                }
                return false;
              },
              child: AcpMessageThread(
                controller: scroll,
                entries: entries,
                followTail: follow,
                awayFromLatest: !follow,
                onStickyPromptTap: () {
                  if (follow) setState(() => follow = false);
                },
                onJumpToLatest: () => setState(() => follow = true),
                searchFocus: focus,
                unreadDivider: divider,
                unreadJumpSerial: unreadJumpSerial,
                imageResolver: loadGeneratedPicture,
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

void main() {
  /// How many rows a jump builds at most, however long the chat is: those on
  /// screen, in the cache area around it and near the ends of the list, at
  /// each of the few places it goes by.
  const mostRowsBuilt = 170;

  setUp(() {
    FluttyTheme.debugUseSystemFonts = true;
    clearAcpInlineImageCache();
  });
  tearDown(() => FluttyTheme.debugUseSystemFonts = false);

  final chat = GlobalKey<_ChatState>();

  Future<void> open(
    WidgetTester tester,
    List<AcpTimelineEntry> entries, {
    bool reduceMotion = false,
  }) async {
    await tester.pumpWidget(
      _Chat(key: chat, entries: entries, reduceMotion: reduceMotion),
    );
    await tester.pumpAndSettle();
  }

  ScrollPosition position() => chat.currentState!.scroll.position;

  /// Goes to the prompt [stop], or to the latest message past the last one.
  void select(WidgetTester tester, int stop) =>
      tester.widget<AcpPromptRail>(find.byType(AcpPromptRail)).onSelected(stop);

  /// Checks that [row] starts [inset] below the top, or that the chat ends too
  /// early for that and the row is on screen above its end.
  void expectAtTop(WidgetTester tester, String row, {double inset = 0}) {
    final rows = chatRowsOnScreen(tester);
    expect(rows.keys, contains(row));
    if (position().extentAfter > 0.5) {
      expect(rows[row], closeTo(inset, 0.5), reason: row);
    } else {
      expect(rows[row], greaterThanOrEqualTo(inset - 0.5), reason: row);
    }
  }

  void expectAtLatest(WidgetTester tester) {
    expect(position().pixels, closeTo(position().maxScrollExtent, 0.5));
    final last = chat.currentState!.entries.last.id;
    expect(chatRowsOnScreen(tester).keys.last, startsWith(last));
  }

  for (final (name, tall, turns) in [
    ('a short chat', false, 25),
    ('a long chat', false, 150),
    ('a chat of tall rows', true, 25),
    ('a long chat of tall rows', true, 60),
  ]) {
    for (final reduceMotion in [false, true]) {
      for (var seed = 0; seed < 2; seed++) {
        testWidgets('jumps in $name end at the target, '
            '${reduceMotion ? 'reduced motion, ' : ''}seed $seed', (
          tester,
        ) async {
          final random = math.Random(seed);
          final entries = generatedChat(random, turns: turns, tall: tall);
          await open(tester, entries, reduceMotion: reduceMotion);
          var serial = 0;
          for (var jump = 0; jump < 12; jump++) {
            final stop = random.nextInt(turns);
            final to = switch (jump % 6) {
              0 || 1 => 'prompt $stop',
              2 => 'the latest message',
              3 => 'the first message',
              _ => 'a search match',
            };
            late AcpTimelineEntry match;
            final built = await countRowsBuilt(() async {
              switch (jump % 6) {
                case 0 || 1:
                  select(tester, stop);
                case 2:
                  select(tester, turns);
                case 3:
                  select(tester, 0);
                case _:
                  final replies = entries
                      .whereType<AcpAssistantMessageEntry>()
                      .toList();
                  match = replies[random.nextInt(replies.length)];
                  chat.currentState!.change(
                    () => chat.currentState!.focus = AcpThreadSearchFocus(
                      entryIndex: entries.indexOf(match),
                      childKey: match.id,
                      entryId: match.id,
                      serial: ++serial,
                    ),
                  );
              }
              await tester.pumpAndSettle();
              // The pictures on screen are there after the jump has ended.
              await tester.pump(const Duration(seconds: 1));
              await tester.pumpAndSettle();
            });
            switch (jump % 6) {
              case 0 || 1:
                expectAtTop(tester, 'prompt-$stop', inset: stop == 0 ? 8 : 0);
              case 2:
                expectAtLatest(tester);
              case 3:
                expectAtTop(tester, 'prompt-0', inset: 8);
                expect(position().extentBefore, 0);
              case _:
                expectAtTop(tester, match.id, inset: 44);
            }
            expect(built, lessThan(mostRowsBuilt), reason: to);
          }
        });
      }
    }
  }

  testWidgets(
    'the scrollbar goes anywhere without laying out what is between',
    (tester) async {
      await open(tester, generatedChat(math.Random(3), turns: 150));
      final last = chat.currentState!.entries.last.id;
      chat.currentState!.change(() => chat.currentState!.follow = false);
      for (final share in [0.0, 1.0, 0.4, 0.9, 0.05, 1.0, 0.0]) {
        final built = await countRowsBuilt(() async {
          position().jumpTo(
            position().minScrollExtent +
                share *
                    (position().maxScrollExtent - position().minScrollExtent),
          );
          await tester.pumpAndSettle();
        });
        expect(built, lessThan(60), reason: 'at $share');
        final rows = chatRowsOnScreen(tester);
        expect(rows.values.first, lessThan(10), reason: 'at $share');
        if (share == 0) expect(rows.keys.first, 'prompt-0');
        if (share == 1) expect(rows.keys.last, last);
      }
    },
  );

  testWidgets('reading on from a jump to either end moves nothing else', (
    tester,
  ) async {
    await open(tester, generatedChat(math.Random(4), turns: 60, tall: true));
    for (final (stop, step) in [(20, 180.0), (45, -180.0)]) {
      select(tester, stop);
      await tester.pumpAndSettle();
      final finger = await tester.startGesture(const Offset(200, 300));
      await finger.moveBy(Offset(0, step.sign * 30));
      await tester.pump();
      var before = chatRowsOnScreen(tester);
      double left() =>
          step > 0 ? position().extentBefore : position().extentAfter;
      for (var move = 0; move < 900 && left() > step.abs(); move++) {
        await finger.moveBy(Offset(0, step));
        await tester.pump();
        final after = chatRowsOnScreen(tester);
        for (final row in after.keys.where(before.containsKey)) {
          expect(
            after[row]! - before[row]!,
            closeTo(step, 0.5),
            reason: '$row, move $move from $stop',
          );
        }
        before = after;
      }
      await finger.up();
      expect(left(), lessThanOrEqualTo(step.abs()));
      position().jumpTo(
        step > 0 ? position().minScrollExtent : position().maxScrollExtent,
      );
      await tester.pumpAndSettle();
      final entries = chat.currentState!.entries;
      expect(
        chatRowsOnScreen(tester).keys,
        contains((step > 0 ? entries.first : entries.last).id),
      );
    }
  });

  testWidgets('a picture that loads after a jump leaves its target in place', (
    tester,
  ) async {
    final entries = generatedChat(math.Random(9), turns: 60);
    for (final turn in [30, 0]) {
      entries.insert(
        entries.indexWhere((entry) => entry.id == 'prompt-$turn') + 1,
        AcpAssistantMessageEntry(
          id: 'picture-$turn',
          markdown: '![picture](/pictures/$turn.png)',
        ),
      );
    }
    await open(tester, entries, reduceMotion: true);
    for (final (stop, top) in [(30, 0.0), (0, 8.0)]) {
      select(tester, stop);
      for (var frame = 0; frame < 4; frame++) {
        await tester.pump();
      }
      double height() =>
          tester.getSize(find.byKey(ValueKey('picture-$stop'))).height;
      final before = height();
      for (var frame = 0; frame < 30; frame++) {
        expect(chatRowsOnScreen(tester)['prompt-$stop'], closeTo(top, 0.5));
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(height(), isNot(closeTo(before, 1)));
    }
  });

  testWidgets('a far jump slides in from where the target was', (tester) async {
    await open(tester, generatedChat(math.Random(5), turns: 120));
    Future<double?> placeOf(String row) async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 40));
      return chatRowsOnScreen(tester)[row];
    }

    select(tester, 20);
    expect(await placeOf('prompt-20'), lessThan(0));
    await tester.pumpAndSettle();
    expectAtTop(tester, 'prompt-20');
    select(tester, 90);
    expect(await placeOf('prompt-90'), greaterThan(0));
    await tester.pumpAndSettle();
    expectAtTop(tester, 'prompt-90');

    // At the latest message, it moves up as it does when it is scrolled to.
    select(tester, 120);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 40));
    expect(position().extentAfter, inExclusiveRange(1, 200));
    await tester.pumpAndSettle();
    expectAtLatest(tester);
  });

  group('while something else goes on', () {
    late List<AcpTimelineEntry> entries;

    Future<void> openLong(WidgetTester tester, {bool tall = false}) {
      entries = generatedChat(math.Random(6), turns: 120, tall: tall);
      return open(tester, entries);
    }

    /// Lets a reply grow every 30 ms, [words] times.
    Future<void> stream(WidgetTester tester, {int words = 40}) async {
      for (var word = 1; word <= words; word++) {
        chat.currentState!.change(
          () => chat.currentState!.entries = [
            ...entries,
            AcpAssistantMessageEntry(
              id: 'live',
              status: AcpStreamStatus.streaming,
              markdown: 'word and more words, ' * word * 2,
            ),
          ],
        );
        await tester.pump(const Duration(milliseconds: 30));
      }
    }

    testWidgets('a jump ends at its target while a reply streams', (
      tester,
    ) async {
      await openLong(tester);
      select(tester, 30);
      await stream(tester);
      expect(chat.currentState!.follow, isFalse);
      expectAtTop(tester, 'prompt-30');

      select(tester, 120);
      await stream(tester);
      expect(chat.currentState!.follow, isTrue);
      await tester.pumpAndSettle();
      expectAtLatest(tester);
      expect(chatRowsOnScreen(tester), contains('live'));
    });

    testWidgets('the later of two jumps wins', (tester) async {
      await openLong(tester, tall: true);
      for (final wait in [0, 20, 60, 150, 230]) {
        select(tester, 10);
        await tester.pump(Duration(milliseconds: wait));
        select(tester, 80);
        await tester.pumpAndSettle();
        expectAtTop(tester, 'prompt-80');

        select(tester, 120);
        await tester.pump(Duration(milliseconds: wait));
        select(tester, 40);
        await tester.pumpAndSettle();
        expectAtTop(tester, 'prompt-40');

        select(tester, 80);
        await tester.pump(Duration(milliseconds: wait));
        select(tester, 120);
        await tester.pumpAndSettle();
        expectAtLatest(tester);
      }
    });

    testWidgets('a jump to where the chat is stops the one before it', (
      tester,
    ) async {
      await openLong(tester);
      var serial = 0;
      void search(int turn) => chat.currentState!.change(
        () => chat.currentState!.focus = AcpThreadSearchFocus(
          entryIndex: entries.indexWhere((it) => it.id == 'prompt-$turn'),
          childKey: 'prompt-$turn',
          entryId: 'prompt-$turn',
          serial: ++serial,
        ),
      );
      for (final turn in [100, 60, 10]) {
        search(turn);
        await tester.pumpAndSettle();
        expectAtTop(tester, 'prompt-$turn', inset: 44);
        search(turn + 1);
        await tester.pump();
        search(turn);
        await tester.pumpAndSettle();
        expectAtTop(tester, 'prompt-$turn', inset: 44);
      }
    });

    testWidgets('only a jump that got to the unread message says so', (
      tester,
    ) async {
      await openLong(tester);
      final unread = isAccessibilityAnnouncement(
        'Showing the first unread message',
      );
      void showUnread() => chat.currentState!.change(
        () => chat.currentState!
          ..divider = AcpThreadUnreadDivider(
            entryIndex: entries.indexWhere((entry) => entry.id == 'prompt-20'),
            earlierHistoryUnavailable: false,
          )
          ..unreadJumpSerial += 1,
      );
      showUnread();
      await tester.pumpAndSettle();
      expect(tester.takeAnnouncements(), contains(unread));

      select(tester, 120);
      await tester.pumpAndSettle();
      showUnread();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      select(tester, 80);
      await tester.pumpAndSettle();
      expectAtTop(tester, 'prompt-80');
      expect(tester.takeAnnouncements(), isNot(contains(unread)));
    });

    testWidgets('a finger on the chat stops a jump', (tester) async {
      await openLong(tester);
      select(tester, 120);
      select(tester, 30);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      final finger = await tester.startGesture(const Offset(200, 300));
      await finger.moveBy(const Offset(0, -30));
      await tester.pump();
      final held = chatRowsOnScreen(tester);
      await tester.pump(const Duration(milliseconds: 500));
      expect(chatRowsOnScreen(tester), held);
      await finger.up();
      await tester.pumpAndSettle();
    });

    testWidgets('a jump does not go on under a finger that rests', (
      tester,
    ) async {
      await openLong(tester);
      for (final stop in [30, 90, 0, 120]) {
        select(tester, stop);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        final finger = await tester.startGesture(const Offset(200, 300));
        await tester.pump();
        final held = chatRowsOnScreen(tester);
        for (var frame = 0; frame < 30; frame++) {
          await tester.pump(const Duration(milliseconds: 30));
          expect(chatRowsOnScreen(tester), held, reason: 'to $stop');
        }
        await finger.up();
        await tester.pumpAndSettle();
        expect(chatRowsOnScreen(tester), held, reason: 'to $stop');
        expect(chat.currentState!.follow, isFalse);
      }
    });

    testWidgets('a tap on a row leaves a jump to the latest message its end', (
      tester,
    ) async {
      final entries = [
        ...generatedChat(math.Random(6), turns: 120, tall: true),
        for (var tool = 0; tool < 3; tool++)
          AcpToolCallEntry(
            id: 'last-tool-$tool',
            toolCall: AcpToolCall(
              id: 'last-tool-$tool',
              title: 'Read',
              kind: AcpToolKind.read,
              status: AcpToolStatus.completed,
            ),
          ),
        AcpAssistantMessageEntry(id: 'last-reply', markdown: 'Done. ' * 100),
      ];
      // Without a slide, the rows take touches while the end is looked for.
      await open(tester, entries, reduceMotion: true);
      select(tester, 30);
      await tester.pumpAndSettle();
      select(tester, 120);
      await tester.pump();
      final row = find.byType(AcpToolCallGroupView).hitTestable();
      await tester.tapAt(tester.getCenter(row.last));
      await tester.pumpAndSettle();
      expect(chat.currentState!.follow, isTrue);
      expectAtLatest(tester);
    });

    testWidgets('a jump ends where it can when a rewind removes its target', (
      tester,
    ) async {
      await openLong(tester);
      for (final wait in [0, 20, 100, 220]) {
        chat.currentState!.change(() => chat.currentState!.entries = entries);
        select(tester, 5);
        await tester.pumpAndSettle();
        select(tester, 100);
        await tester.pump(Duration(milliseconds: wait));
        final cut = entries.indexWhere((entry) => entry.id == 'prompt-60');
        chat.currentState!.change(
          () => chat.currentState!.entries = entries.sublist(0, cut),
        );
        await tester.pumpAndSettle();
        expect(chatRowsOnScreen(tester), isNotEmpty);
        expect(position().outOfRange, isFalse);

        // The chat screen goes to the newest message after its own rewind.
        chat.currentState!.change(() => chat.currentState!.follow = true);
        await tester.pumpAndSettle();
        expectAtLatest(tester);
      }
    });

    testWidgets('a rewind elsewhere leaves a jump its target', (tester) async {
      await openLong(tester);
      for (final wait in [0, 20, 100, 220]) {
        chat.currentState!.change(() => chat.currentState!.entries = entries);
        select(tester, 120);
        await tester.pumpAndSettle();
        select(tester, 30);
        await tester.pump(Duration(milliseconds: wait));
        final cut = entries.indexWhere((entry) => entry.id == 'prompt-60');
        chat.currentState!.change(
          () => chat.currentState!.entries = entries.sublist(0, cut),
        );
        await tester.pumpAndSettle();
        expectAtTop(tester, 'prompt-30');
      }
    });

    testWidgets('a rewind elsewhere leaves the reader at a prompt that was '
        'sent many times', (tester) async {
      await open(tester, [
        for (var turn = 0; turn < 60; turn++) ...[
          AcpUserPromptEntry(
            id: 'prompt-$turn',
            parts: const [AcpTextPart('Continue')],
          ),
          AcpAssistantMessageEntry(id: 'reply-$turn', markdown: 'Done ' * 200),
        ],
      ]);
      select(tester, 30);
      await tester.pumpAndSettle();
      chat.currentState!.change(
        () => chat.currentState!.entries = chat.currentState!.entries.sublist(
          0,
          80,
        ),
      );
      await tester.pumpAndSettle();
      expectAtTop(tester, 'prompt-30');
    });

    testWidgets('a jump ends at its target while the rest of the chat loads', (
      tester,
    ) async {
      await openLong(tester);
      await tester.pumpWidget(const SizedBox());
      final start = entries.indexWhere((entry) => entry.id == 'prompt-40');
      await open(tester, entries.sublist(0, start));
      select(tester, 3);
      for (var end = start; end < entries.length; end += 25) {
        chat.currentState!.change(
          () => chat.currentState!.entries = entries.sublist(0, end),
        );
        await tester.pump(const Duration(milliseconds: 16));
      }
      await tester.pumpAndSettle();
      expectAtTop(tester, 'prompt-3');
    });

    testWidgets('the arrow keys and a screen reader go on from a jump', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      await openLong(tester);
      final rail = find.byKey(const ValueKey('acp-user-prompt-navigation'));
      final focus = Focus.of(tester.element(rail))..requestFocus();
      for (final stop in [110, 20, 90]) {
        select(tester, stop);
        await tester.pumpAndSettle();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        await tester.pumpAndSettle();
        expectAtTop(tester, 'prompt-${stop - 1}');
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        // The next one comes before that jump has ended.
        await tester.pump(const Duration(milliseconds: 50));
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pumpAndSettle();
        expectAtTop(tester, 'prompt-${stop + 1}');
        expect(focus.hasPrimaryFocus, isTrue);
        expect([
          for (final row in find.semantics.byLabel('Your message').evaluate())
            row.value.split('.').first,
        ], contains('Prompt ${stop + 1}'));
        expect(
          find.semantics.byLabel('Your messages').evaluate().single.value,
          startsWith('Message ${stop + 2} of '),
        );
      }
      semantics.dispose();
    });

    testWidgets('sending ends a jump', (tester) async {
      await openLong(tester);
      select(tester, 30);
      await tester.pump(const Duration(milliseconds: 20));
      chat.currentState!.change(() => chat.currentState!.follow = true);
      await tester.pumpAndSettle();
      expectAtLatest(tester);
    });
  });

  testWidgets('an unread divider far away ends below the pinned prompt', (
    tester,
  ) async {
    final entries = generatedChat(math.Random(7), turns: 150, tall: true);
    await open(tester, entries);
    for (final turn in [12, 130, 70]) {
      final at = entries.indexWhere((entry) => entry.id == 'prompt-$turn') + 1;
      final built = await countRowsBuilt(() async {
        chat.currentState!.change(
          () => chat.currentState!
            ..divider = AcpThreadUnreadDivider(
              entryIndex: at,
              earlierHistoryUnavailable: false,
            )
            ..unreadJumpSerial += 1,
        );
        await tester.pumpAndSettle();
      });
      expect(built, lessThan(mostRowsBuilt));
      final rows = chatRowsOnScreen(tester).values;
      expect(rows.any((top) => (top - 44).abs() < 0.5), isTrue);
    }
  });

  testWidgets('a search match in a tool call far away is opened and shown', (
    tester,
  ) async {
    final entries = generatedChat(math.Random(8), turns: 150);
    await open(tester, entries);
    final tools = entries.whereType<AcpToolCallEntry>().toList();
    var serial = 0;
    for (final tool in [tools[20], tools[tools.length - 20], tools[150]]) {
      chat.currentState!.change(
        () => chat.currentState!.focus = AcpThreadSearchFocus(
          entryIndex: entries.indexOf(tool),
          childKey: tool.id,
          entryId: tool.id,
          serial: ++serial,
        ),
      );
      await tester.pumpAndSettle();
      final row = find.byKey(ValueKey('group-tool-${tool.id}'));
      final shown = row.evaluate().isEmpty
          ? find.byKey(ValueKey(tool.id))
          : row;
      expect(tester.getTopLeft(shown.first).dy, closeTo(44, 8.5));
    }
    expect(find.byType(AcpToolCallGroupView), findsWidgets);
  });
}
