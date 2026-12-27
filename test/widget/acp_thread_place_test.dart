import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart';
import 'package:monkeyssh/presentation/widgets/acp_inline_image.dart';
import 'package:monkeyssh/presentation/widgets/acp_message_thread.dart';

import '../support/generated_chat.dart';

void main() {
  setUp(() {
    FluttyTheme.debugUseSystemFonts = true;
    clearAcpInlineImageCache();
  });
  tearDown(() => FluttyTheme.debugUseSystemFonts = false);

  late ScrollController controller;
  (AcpThreadScrollAnchor, double)? place;

  /// Opens the chat, at [place] when it was left there.
  Future<void> open(
    WidgetTester tester,
    List<AcpTimelineEntry> entries, {
    bool follow = false,
    double height = 600,
  }) async {
    controller = ScrollController(initialScrollOffset: place?.$2 ?? 0);
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: FluttyTheme.dark,
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 390,
              height: height,
              child: AcpMessageThread(
                key: UniqueKey(),
                controller: controller,
                entries: entries,
                followTail: follow,
                imageResolver: loadGeneratedPicture,
                initialScrollAnchor: place?.$1,
                onReaderMoved: (row, offset) => place = (row, offset),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  for (final tall in [false, true]) {
    for (var seed = 0; seed < 6; seed++) {
      testWidgets(
        'a ${tall ? 'tall ' : ''}chat opens where it was left, seed $seed',
        (tester) async {
          final random = math.Random(seed);
          final entries = generatedChat(random, turns: 40, tall: tall);
          place = null;
          await open(tester, entries);
          for (var visit = 0; visit < 5; visit++) {
            final position = controller.position;
            // Both ends are places too.
            position.jumpTo(switch (visit) {
              3 => position.minScrollExtent,
              4 => position.maxScrollExtent,
              _ => (position.pixels - 6000 + random.nextInt(9000)).clamp(
                position.minScrollExtent,
                position.maxScrollExtent,
              ),
            });
            await tester.pumpAndSettle();
            final left = chatRowsOnScreen(tester);
            expect(place!.$1.childKey, left.keys.first);

            await tester.pumpWidget(const SizedBox.shrink());
            final built = await countRowsBuilt(() => open(tester, entries));
            final found = chatRowsOnScreen(tester);
            expect(found.keys, left.keys);
            for (final MapEntry(key: row, value: top) in left.entries) {
              expect(found[row], closeTo(top, 0.5), reason: row);
            }
            // Those on screen and near it, however far that is from the end.
            expect(built, lessThan(40));
          }
        },
      );
    }
  }

  testWidgets('a chat that has grown at both ends opens where it was left', (
    tester,
  ) async {
    final entries = generatedChat(math.Random(2), turns: 60);
    int prompt(int turn) =>
        entries.indexWhere((entry) => entry.id == 'prompt-$turn');
    place = null;
    await open(tester, entries.sublist(prompt(20), prompt(40)));
    final position = controller.position;
    position.jumpTo((position.minScrollExtent + position.maxScrollExtent) / 2);
    await tester.pumpAndSettle();
    final left = chatRowsOnScreen(tester);

    await tester.pumpWidget(const SizedBox.shrink());
    final built = await countRowsBuilt(() => open(tester, entries));
    final found = chatRowsOnScreen(tester);
    expect(found.keys, left.keys);
    for (final MapEntry(key: row, value: top) in left.entries) {
      expect(found[row], closeTo(top, 0.5), reason: row);
    }
    expect(built, lessThan(40));
  });

  testWidgets('a chat left at a row that is gone opens at the newest', (
    tester,
  ) async {
    final entries = generatedChat(math.Random(1), turns: 20);
    place = (
      const AcpThreadScrollAnchor(entryId: 'gone', childKey: 'gone'),
      37,
    );
    await open(tester, entries, follow: true);
    expect(chatRowsOnScreen(tester).keys.last, entries.last.id);
  });
}
