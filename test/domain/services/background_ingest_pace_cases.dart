// ignore_for_file: public_member_api_docs

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/services/background_ingest_pace.dart';

/// Registers tests for [BackgroundIngestPace].
void registerDomainServicesBackgroundIngestPaceTests() {
  group('background_ingest_pace', () {
    const alone = Duration(milliseconds: 8);

    test('one or two pumps pause as they would alone', () {
      expect(BackgroundIngestPace.running, 0);
      expect(BackgroundIngestPace.pause(alone), alone);
      final leaves = [BackgroundIngestPace.enter()];
      expect(BackgroundIngestPace.pause(alone), alone);
      leaves.add(BackgroundIngestPace.enter());
      expect(BackgroundIngestPace.pause(alone), alone);
      for (final leave in leaves) {
        leave();
      }
      expect(BackgroundIngestPace.running, 0);
    });

    test('more pumps take no larger share of the time together', () {
      final leaves = <void Function()>[];
      for (var pumps = 1; pumps <= 9; pumps++) {
        leaves.add(BackgroundIngestPace.enter());
        expect(BackgroundIngestPace.running, pumps);
        // Turns per pause, of all pumps together.
        expect(
          pumps / BackgroundIngestPace.stretch,
          lessThanOrEqualTo(2),
          reason: '$pumps pumps',
        );
      }
      for (final leave in leaves) {
        leave();
      }
      expect(BackgroundIngestPace.pause(alone), alone);
    });

    test('leaving twice counts once', () {
      final leave = BackgroundIngestPace.enter();
      final other = BackgroundIngestPace.enter();
      leave();
      leave();
      expect(BackgroundIngestPace.running, 1);
      other();
      expect(BackgroundIngestPace.running, 0);
    });
  });
}
