// ignore_for_file: public_member_api_docs

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/domain/services/user_engagement.dart';
import 'package:monkeyssh/presentation/widgets/ambient_clock.dart';
import 'package:monkeyssh/presentation/widgets/ambient_progress_bar.dart';
import 'package:monkeyssh/presentation/widgets/cursor_block.dart';

/// Motion that lasts as long as an agent works must not hold the display at
/// its full refresh rate.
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

    Widget bars({bool animate = true}) => MaterialApp(
      home: TickerMode(
        enabled: animate,
        child: const Column(
          children: [
            AmbientProgressBar(
              color: Colors.teal,
              backgroundColor: Colors.grey,
            ),
            AmbientProgressBar(
              color: Colors.teal,
              backgroundColor: Colors.grey,
            ),
            CursorBlock(size: 12),
          ],
        ),
      ),
    );

    testWidgets('any number of indicators share two frames a second', (
      tester,
    ) async {
      await tester.pumpWidget(bars());
      await tester.pump();
      final frames = await framesDuring(tester, const Duration(seconds: 10));
      expect(frames, inInclusiveRange(17, 19));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('slow down when left alone and stop off screen', (
      tester,
    ) async {
      await tester.pumpWidget(bars());
      await tester.pump();
      level.value = UserEngagement.idle;
      expect(
        await framesDuring(tester, const Duration(seconds: 10)),
        inInclusiveRange(5, 7),
      );
      level.value = UserEngagement.away;
      expect(await framesDuring(tester, const Duration(seconds: 10)), 0);
      level.value = UserEngagement.interacting;
      expect(
        await framesDuring(tester, const Duration(seconds: 2)),
        greaterThan(2),
      );
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('rest while covered and with reduced motion', (tester) async {
      await tester.pumpWidget(bars());
      await tester.pumpWidget(bars(animate: false));
      expect(await framesDuring(tester, const Duration(seconds: 3)), 0);

      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(disableAnimations: true),
          child: MaterialApp(home: Builder(builder: (_) => bars())),
        ),
      );
      tester.platformDispatcher.accessibilityFeaturesTestValue =
          const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(
        tester.platformDispatcher.clearAccessibilityFeaturesTestValue,
      );
      await tester.pump();
      expect(await framesDuring(tester, const Duration(seconds: 3)), 0);
    });

    testWidgets('a decorative cursor blinks a few times and then rests', (
      tester,
    ) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Center(child: CursorBlock.decorative(size: 14)),
        ),
      );
      await tester.pump();
      expect(
        await framesDuring(tester, AmbientClock.beat * 14),
        inInclusiveRange(11, 12),
      );
      expect(await framesDuring(tester, const Duration(seconds: 5)), 0);
      expect(
        tester.renderObject(find.byType(CursorBlock)),
        paints..rrect(),
        reason: 'It rests visible.',
      );
    });
  });
}
