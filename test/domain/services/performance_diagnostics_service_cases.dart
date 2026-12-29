import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/services/performance_diagnostics_service.dart';

import '../../helpers/recording_diagnostics_logger.dart';

FrameTiming _frame({required int buildMicros, required int rasterMicros}) {
  // Build runs first on the UI thread, then raster on the GPU thread.
  const vsyncStart = 0;
  const buildStart = 0;
  final buildFinish = buildStart + buildMicros;
  final rasterStart = buildFinish;
  final rasterFinish = rasterStart + rasterMicros;
  return FrameTiming(
    vsyncStart: vsyncStart,
    buildStart: buildStart,
    buildFinish: buildFinish,
    rasterStart: rasterStart,
    rasterFinish: rasterFinish,
    rasterFinishWallTime: rasterFinish,
    frameNumber: PlatformDispatcher.instance.frameData.frameNumber,
  );
}

/// Registers tests from performance_diagnostics_service_test.dart.
void registerDomainServicesPerformanceDiagnosticsServiceTests() {
  group('performance_diagnostics_service', () {
    group('PerformanceDiagnosticsService frame jank', () {
      late RecordingDiagnosticsLogger logger;
      late PerformanceDiagnosticsService service;

      setUp(() {
        logger = RecordingDiagnosticsLogger();
        service = PerformanceDiagnosticsService(logger: logger);
      });

      test('ignores frames within budget', () {
        service.handleTimings([_frame(buildMicros: 6000, rasterMicros: 5000)]);
        expect(logger.events, isEmpty);
      });

      test('flags a UI-thread bound janky frame', () {
        service.handleTimings([
          _frame(buildMicros: 1200 * 1000, rasterMicros: 4000),
        ]);
        expect(logger.events, hasLength(1));
        final event = logger.events.single;
        expect(event.category, 'perf.frame');
        expect(event.message, 'jank');
        expect(event.fields['bound'], 'ui');
        expect(event.fields['buildMs'], 1200);
      });

      test('flags a raster-thread bound janky frame', () {
        service.handleTimings([
          _frame(buildMicros: 3000, rasterMicros: 900 * 1000),
        ]);
        expect(logger.events, hasLength(1));
        expect(logger.events.single.fields['bound'], 'raster');
        expect(logger.events.single.fields['rasterMs'], 900);
      });

      test('sums up frames that paint a terminal, by the way it draws', () {
        TestWidgetsFlutterBinding.ensureInitialized();
        service.start();
        logger.events.clear();
        void frames(int count, {required int? textureRowsPercent}) {
          for (var i = 1; i <= count; i++) {
            service
              ..noteTerminalFrame(textureRowsPercent: textureRowsPercent)
              ..handleTimings([_frame(buildMicros: i * 10, rasterMicros: i)]);
          }
        }

        // Other frames do not count, nor does a sum that the switch cuts short.
        for (var i = 0; i < 400; i++) {
          service.handleTimings([_frame(buildMicros: 100, rasterMicros: 100)]);
        }
        frames(299, textureRowsPercent: null);
        expect(logger.events, isEmpty);
        frames(300, textureRowsPercent: 90);
        frames(300, textureRowsPercent: null);

        expect(logger.events, hasLength(2));
        expect(logger.events.first.message, 'terminal');
        expect(logger.events.first.fields, {
          'glyphTexture': true,
          'textureRowsPercent': 90,
          'frames': 300,
          'buildMedianUs': 1510,
          'buildP90Us': 2710,
          'rasterMedianUs': 151,
          'rasterP90Us': 271,
        });
        expect(logger.events.last.fields['glyphTexture'], isFalse);
      });
    });
  });
}
