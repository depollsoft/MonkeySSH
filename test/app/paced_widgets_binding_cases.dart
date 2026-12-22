// ignore_for_file: public_member_api_docs

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/app/paced_widgets_binding.dart';
import 'package:monkeyssh/domain/services/user_engagement.dart';

void registerAppPacedWidgetsBindingTests() {
  group('FramePacer', () {
    const vsync = Duration(microseconds: 8333);

    /// Counts the frames an animation that never ends gets in [time] on a
    /// 120 Hz display.
    int framesIn(FramePacer pacer, Duration time, UserEngagement level) {
      var frames = 0;
      final start = (pacer.lastFrame ?? Duration.zero) + vsync;
      for (var now = start; now < start + time; now += vsync) {
        if (pacer.waitFor(now, level) > Duration.zero) continue;
        pacer.lastFrame = now;
        frames++;
      }
      return frames;
    }

    test('draws every frame while the user interacts', () {
      expect(
        framesIn(
          FramePacer(),
          const Duration(seconds: 10),
          UserEngagement.interacting,
        ),
        inInclusiveRange(1199, 1201),
      );
    });

    test('slows an endless animation, but not its first moments', () {
      final pacer = FramePacer();
      const burst = FramePacer.burst;
      expect(
        framesIn(pacer, burst, UserEngagement.watching),
        inInclusiveRange(179, 181),
        reason: 'A transition stays smooth.',
      );
      expect(
        framesIn(pacer, const Duration(seconds: 10), UserEngagement.watching),
        inInclusiveRange(290, 310),
      );
      expect(
        framesIn(pacer, const Duration(seconds: 10), UserEngagement.idle),
        inInclusiveRange(95, 105),
      );

      // Something new after a pause is smooth again.
      final later = pacer.lastFrame! + const Duration(milliseconds: 200);
      expect(pacer.waitFor(later, UserEngagement.idle), Duration.zero);
      pacer.lastFrame = later;
      expect(pacer.waitFor(later + vsync, UserEngagement.idle), Duration.zero);
    });

    test('a touch ends the wait and starts a new burst', () {
      final pacer = FramePacer();
      framesIn(pacer, const Duration(seconds: 5), UserEngagement.idle);
      final now = pacer.lastFrame! + vsync;
      expect(pacer.waitFor(now, UserEngagement.idle), isNot(Duration.zero));
      expect(pacer.waitFor(now, UserEngagement.interacting), Duration.zero);
      pacer.lastFrame = now;
      expect(
        pacer.waitFor(now + vsync, UserEngagement.watching),
        Duration.zero,
      );
    });
  });
}
