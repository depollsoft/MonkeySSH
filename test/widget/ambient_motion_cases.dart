// ignore_for_file: public_member_api_docs

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/domain/services/user_engagement.dart';
import 'package:monkeyssh/presentation/widgets/acp_tool_chrome.dart';
import 'package:monkeyssh/presentation/widgets/cursor_block.dart';

/// Motion looks the same whether or not anybody touches the app, and costs
/// nothing off screen.
void registerWidgetAmbientMotionTests() {
  group('ambient motion', () {
    final level = UserEngagementMonitor.instance.level;
    tearDown(() => level.value = UserEngagement.interacting);

    /// Runs the app for [time] and returns how many frames it asked for.
    Future<int> framesDuring(WidgetTester tester, Duration time) async {
      const step = Duration(milliseconds: 10);
      var frames = 0;
      for (var left = time; left > Duration.zero; left -= step) {
        await tester.binding.delayed(step);
        if (tester.binding.hasScheduledFrame) {
          frames++;
          await tester.pump();
        }
      }
      return frames;
    }

    Widget cursors({bool animate = true}) => MaterialApp(
      home: TickerMode(
        enabled: animate,
        child: const Column(
          children: [CursorBlock(size: 12), CursorBlock(size: 14)],
        ),
      ),
    );

    testWidgets('cursors blink together, touched or not, and stop off screen', (
      tester,
    ) async {
      await tester.pumpWidget(cursors());
      await tester.pump();
      for (final onScreen in [
        UserEngagement.interacting,
        UserEngagement.watching,
      ]) {
        level.value = onScreen;
        expect(
          await framesDuring(tester, const Duration(seconds: 10)),
          inInclusiveRange(17, 20),
        );
      }
      level.value = UserEngagement.away;
      expect(await framesDuring(tester, const Duration(seconds: 10)), 0);
      level.value = UserEngagement.interacting;
      expect(
        await framesDuring(tester, const Duration(seconds: 2)),
        greaterThan(2),
      );
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('cursors rest while covered and with reduced motion', (
      tester,
    ) async {
      await tester.pumpWidget(cursors());
      await tester.pumpWidget(cursors(animate: false));
      expect(await framesDuring(tester, const Duration(seconds: 3)), 0);

      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      await tester.pumpWidget(cursors());
      await tester.pump();
      expect(await framesDuring(tester, const Duration(seconds: 3)), 0);
    });

    testWidgets('a running time draws only when its text changes', (
      tester,
    ) async {
      final started = tester.binding.clock.now();
      await tester.pumpWidget(
        MaterialApp(
          home: AcpToolElapsedLabel(
            active: true,
            startedAt: started,
            now: tester.binding.clock.now,
          ),
        ),
      );
      await tester.pump();
      // Tenths of a second, four times a second as before.
      expect(
        await framesDuring(tester, const Duration(seconds: 9)),
        inInclusiveRange(34, 37),
      );
      await framesDuring(tester, const Duration(seconds: 2));
      expect(
        await framesDuring(tester, const Duration(seconds: 20)),
        inInclusiveRange(19, 21),
      );
      await tester.pumpWidget(const SizedBox());
    });
  });
}
