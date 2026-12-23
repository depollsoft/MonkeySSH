import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/domain/models/terminal_theme.dart' show contrastRatio;
import 'package:monkeyssh/presentation/widgets/acp_prompt_rail.dart';

import '../helpers/prompt_rail.dart';

void main() {
  late List<int> selected;
  late int behindTaps;

  setUp(() {
    selected = [];
    behindTaps = 0;
  });

  /// Pumps a rail of [count] messages over a page that counts its taps.
  Future<void> pumpRail(
    WidgetTester tester, {
    required int count,
    int current = 0,
    bool prominent = true,
    bool overContent = false,
    double room = 120,
    ThemeData? theme,
  }) async {
    var reading = current;
    var active = false;
    await tester.pumpWidget(
      MaterialApp(
        theme: theme ?? FluttyTheme.dark,
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => Stack(
              children: [
                Positioned.fill(
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => behindTaps += 1,
                  ),
                ),
                Positioned(
                  right: 0,
                  top: 200,
                  width: 44,
                  height: AcpPromptRail.heightFor(count, room),
                  child: AcpPromptRail(
                    count: count,
                    current: reading,
                    labelAt: (index) => 'message text $index',
                    onSelected: (index) => setState(() {
                      selected.add(index);
                      reading = index;
                    }),
                    onActiveChanged: (value) {
                      if (context.mounted) setState(() => active = value);
                    },
                    prominent: prominent || active,
                    overContent: overContent,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// Where the [slot]th dot from the top of the strip is.
  Offset dot(WidgetTester tester, int slot) =>
      tester.getRect(promptRail).topCenter + Offset(0, 10 + (slot + 0.5) * 8);

  testWidgets('names each message under the finger and jumps on release', (
    tester,
  ) async {
    final ticks = <Object?>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'HapticFeedback.vibrate') ticks.add(call.arguments);
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    await pumpRail(tester, count: 6);
    expect(find.textContaining('message text'), findsNothing);

    final rect = tester.getRect(promptRail);
    final gesture = await tester.startGesture(dot(tester, 0));
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('message text 0'), findsOneWidget);
    expect(find.text('1 of 6'), findsOneWidget);

    await gesture.moveBy(const Offset(0, 16));
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('message text 2'), findsOneWidget);
    expect(ticks, hasLength(2));
    expect(selected, isEmpty);
    // The name stands clear of the strip and the finger on it.
    expect(
      tester.getRect(find.byKey(const ValueKey('acp-prompt-rail-label'))).right,
      lessThan(rect.left),
    );

    await gesture.up();
    await tester.pump();
    expect(selected, [2]);
    expect(find.textContaining('message text'), findsNothing);
  });

  testWidgets('a drag onto the line below the last message is the latest', (
    tester,
  ) async {
    await pumpRail(tester, count: 6);
    for (final slot in [0, 5]) {
      final gesture = await tester.startGesture(dot(tester, slot));
      await gesture.moveTo(latestLine(tester));
      await tester.pump();
      expect(find.text('Latest'), findsOneWidget);
      await gesture.up();
      await tester.pumpAndSettle();
    }
    expect(selected, [6, 6]);
  });

  testWidgets('one drag reaches every message of a long chat', (tester) async {
    await pumpRail(tester, count: 200, current: 100);
    expect(tester.getSize(promptRail).height, lessThanOrEqualTo(120));

    var gesture = await tester.startGesture(tester.getCenter(promptRail));
    await gesture.moveTo(Offset(tester.getCenter(promptRail).dx, 40));
    await tester.pump();
    expect(find.text('1 of 200'), findsOneWidget);
    await gesture.moveTo(Offset(tester.getCenter(promptRail).dx, 560));
    await tester.pump();
    expect(find.text('Latest'), findsOneWidget);
    await gesture.up();
    await tester.pumpAndSettle();
    expect(selected, [200]);

    gesture = await tester.startGesture(tester.getCenter(promptRail));
    await gesture.moveTo(Offset(tester.getCenter(promptRail).dx, 40));
    await gesture.up();
    expect(selected, [200, 0]);
  });

  for (final overContent in [false, true]) {
    testWidgets('a touch the system takes away jumps nowhere '
        '(${overContent ? 'over the text' : 'in a gutter'})', (tester) async {
      await pumpRail(tester, count: 6, overContent: overContent);
      final gesture = await tester.startGesture(dot(tester, 0));
      await gesture.moveBy(const Offset(0, 24));
      await gesture.moveBy(const Offset(0, 8));
      await tester.pump();
      expect(find.textContaining('message text'), findsOneWidget);
      await gesture.cancel();
      await tester.pump();
      expect(selected, isEmpty);
      expect(find.textContaining('message text'), findsNothing);
    });

    testWidgets('a tap on the line jumps to the latest '
        '(${overContent ? 'over the text' : 'in a gutter'})', (tester) async {
      await pumpRail(tester, count: 6, overContent: overContent);
      await tester.tapAt(latestLine(tester));
      await tester.pump();
      expect(selected, [6]);
      expect(behindTaps, 0);
    });

    testWidgets('a mouse clicks to the message it was shown '
        '(${overContent ? 'over the text' : 'in a gutter'})', (tester) async {
      // More messages than dots, so pointing must not move the window.
      await pumpRail(tester, count: 20, overContent: overContent);
      final last = dot(tester, 8);
      expect(last.dy, lessThan(latestLine(tester).dy));
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      await mouse.addPointer(location: Offset.zero);
      await mouse.moveTo(last);
      await tester.pumpAndSettle();
      expect(find.text('message text 8'), findsOneWidget);
      await mouse.down(last);
      await mouse.up();
      await tester.pumpAndSettle();
      expect(selected, [8]);

      // Reading that message moved the dots under the mouse, which now names
      // the one it is over. Another click picks that one.
      final named = [
        for (var index = 0; index < 20; index += 1)
          if (find.text('message text $index').evaluate().isNotEmpty) index,
      ];
      expect(named, hasLength(1));
      expect(named.single, isNot(8));
      await mouse.down(last);
      await mouse.up();
      await tester.pumpAndSettle();
      expect(selected, [8, ...named]);
      expect(behindTaps, 0);
      await mouse.moveTo(Offset.zero);
      await tester.pump();
      expect(find.textContaining('message text'), findsNothing);
    });
  }

  testWidgets('over the text only a drag moves it', (tester) async {
    await pumpRail(tester, count: 6, overContent: true);
    await tester.tapAt(dot(tester, 3));
    await tester.pump();
    expect(behindTaps, 1);
    expect(selected, isEmpty);

    await jumpToPromptStop(tester, 4);
    expect(selected, [4]);
    expect(behindTaps, 1);
  });

  testWidgets('over the text it rests out of the way', (tester) async {
    await pumpRail(tester, count: 6, prominent: false, overContent: true);
    expect(promptRailShows(tester), isFalse);
    expect(promptRailRests(tester), isFalse);
    await tester.tapAt(latestLine(tester));
    await tester.pump();
    expect(behindTaps, 1);
    expect(selected, isEmpty);
  });

  testWidgets('in a gutter it rests faded and in reach', (tester) async {
    await pumpRail(tester, count: 6, prominent: false);
    expect(promptRailRests(tester), isTrue);

    // It comes back in full under the finger.
    final gesture = await tester.startGesture(dot(tester, 2));
    await tester.pumpAndSettle();
    expect(promptRailShows(tester), isTrue);
    expect(find.text('message text 2'), findsOneWidget);
    await gesture.up();
    await tester.pumpAndSettle();
    expect(selected, [2]);
    expect(promptRailRests(tester), isTrue);

    await tester.tapAt(latestLine(tester));
    await tester.pump();
    expect(selected, [2, 6]);
    expect(behindTaps, 0);
  });

  for (final (name, theme) in [
    ('dark', FluttyTheme.dark),
    ('light', FluttyTheme.light),
  ]) {
    testWidgets('fades at rest but stays legible in the $name theme', (
      tester,
    ) async {
      // The contrast of the least visible of the other dots and the line, and
      // of the dot for the message being read.
      ({double others, double current}) contrast() {
        final colors = <Color>[];
        expect(
          find.descendant(of: promptRail, matching: find.byType(CustomPaint)),
          paints..everything((method, arguments) {
            if (method == #drawCircle || method == #drawRRect) {
              colors.add((arguments.last as Paint).color);
            }
            return true;
          }),
        );
        expect(colors, hasLength(7));
        final contrasts = [
          for (final color in colors)
            contrastRatio(color, theme.scaffoldBackgroundColor),
        ];
        final current = contrasts.removeAt(2);
        return (others: contrasts.reduce(math.min), current: current);
      }

      await pumpRail(tester, count: 6, current: 2, theme: theme);
      await tester.pumpAndSettle();
      final full = contrast();
      await pumpRail(
        tester,
        count: 6,
        current: 2,
        prominent: false,
        theme: theme,
      );
      await tester.pumpAndSettle();
      final resting = contrast();
      expect(resting.others, inInclusiveRange(3, full.others * 0.7));
      expect(resting.current, inInclusiveRange(3, full.current));
    });
  }

  testWidgets('the arrow keys step while it has focus', (tester) async {
    await pumpRail(tester, count: 3, current: 1, prominent: false);
    Focus.of(tester.element(promptRail)).requestFocus();
    await tester.pumpAndSettle();
    expect(promptRailShows(tester), isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    // Down to the last message, on to the latest, and back.
    expect(selected, [2, 3, 2]);
  });

  testWidgets('a screen reader steps through the messages', (tester) async {
    final semantics = tester.ensureSemantics();
    // Reachable even while the strip has gone from over the text.
    await pumpRail(tester, count: 3, prominent: false, overContent: true);
    final node = find.semantics.byLabel('Your messages');
    expect(
      node,
      isSemantics(
        value: 'Message 1 of 3: message text 0',
        increasedValue: 'Message 2 of 3: message text 1',
        hasIncreaseAction: true,
        hasDecreaseAction: false,
      ),
    );
    tester.semantics.increase(node);
    await tester.pump();
    expect(selected, [1]);
    expect(node, isSemantics(hasIncreaseAction: true, hasDecreaseAction: true));
    // Past the last message is the newest end of the chat.
    for (var step = 0; step < 2; step += 1) {
      tester.semantics.increase(node);
      await tester.pump();
    }
    expect(selected, [1, 2, 3]);
    expect(node, isSemantics(value: 'Latest', hasIncreaseAction: false));
    semantics.dispose();
  });
}
