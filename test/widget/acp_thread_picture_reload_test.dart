import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart';
import 'package:monkeyssh/presentation/widgets/acp_inline_image.dart';
import 'package:monkeyssh/presentation/widgets/acp_message_thread.dart';

void main() {
  setUp(() {
    FluttyTheme.debugUseSystemFonts = true;
    clearAcpInlineImageCache();
  });
  tearDown(() => FluttyTheme.debugUseSystemFonts = false);

  AcpAssistantMessageEntry text(String id) =>
      AcpAssistantMessageEntry(id: id, markdown: '$id ' * 60);

  // What stands for a picture that cannot be shown is smaller than its room
  // while it loads. At the edge of the cache area, shrinking to it took the
  // message out of there and back in, which loaded the picture again.
  for (final (name, pictures, after, anchor) in [
    ('one picture', 1, 8, 'before-0'),
    ('three pictures', 3, 8, 'before-0'),
    ('a picture just before the last message', 1, 1, 'before-0'),
    ('three pictures in the older part', 3, 8, 'after-7'),
  ]) {
    testWidgets('$name that cannot be shown loads once wherever the chat '
        'stops', (tester) async {
      var loads = 0;
      final scroll = ScrollController();
      addTearDown(scroll.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: FluttyTheme.dark,
          home: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 390,
              height: 600,
              child: Material(
                child: AcpMessageThread(
                  controller: scroll,
                  initialScrollAnchor: AcpThreadScrollAnchor(
                    entryId: anchor,
                    childKey: anchor,
                  ),
                  imageResolver: (_) async {
                    loads++;
                    await Future<void>.delayed(
                      const Duration(milliseconds: 50),
                    );
                    return null;
                  },
                  entries: [
                    for (var i = 0; i < 8; i++) text('before-$i'),
                    AcpAssistantMessageEntry(
                      id: 'pictures',
                      markdown: [
                        for (var i = 0; i < pictures; i++)
                          '![picture](/pictures/$i.png)',
                      ].join('\n\n'),
                    ),
                    for (var i = 0; i < after; i++) text('after-$i'),
                    AcpAssistantMessageEntry(id: 'end', markdown: 'end ' * 900),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Comes to the message from the side on which the list starts, or ends
      // in its older part, and goes past it.
      final older = anchor != 'before-0';
      for (var i = 0; i < 5; i++) {
        final position = scroll.position;
        scroll.jumpTo(
          older ? position.minScrollExtent : position.maxScrollExtent,
        );
        await tester.pumpAndSettle();
      }
      final message = find.byKey(const ValueKey('pictures'));
      var stops = 0;
      while (stops == 0 || message.evaluate().isNotEmpty) {
        loads = 0;
        scroll.jumpTo(scroll.offset + (older ? 20 : -20));
        for (var frame = 0; frame < 60; frame++) {
          await tester.pump(const Duration(milliseconds: 16));
        }
        final reason = 'at ${scroll.offset}';
        expect(loads, lessThanOrEqualTo(pictures), reason: reason);
        expect(tester.binding.hasScheduledFrame, isFalse, reason: reason);
        if (message.evaluate().isNotEmpty) stops++;
      }
      // All the way through the viewport and the cache area.
      expect(stops, greaterThan(30));
    });
  }
}
