import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';

import 'diagnostics_log_service.dart';

/// Logs janky frames so a hang can be attributed to the correct thread.
///
/// Flutter runs the build/layout/paint phase on the UI (Dart) thread and the
/// rasterization/compositing phase on the raster (GPU) thread. A frozen UI can
/// come from either: heavy parsing/layout (UI thread) or compositing many large
/// images (raster thread). [FrameTiming] reports both durations per frame, so a
/// frame that exceeds [_jankThreshold] is logged with its build and raster cost.
/// This discriminates "our terminal parse/layout is slow" from "image
/// compositing is slow" without guessing.
///
/// Gated to diagnostics-enabled builds via [DiagnosticsLogService.enabled]; in
/// other builds it never registers a callback and costs nothing.
class PerformanceDiagnosticsService {
  /// Creates a performance diagnostics service backed by [logger].
  PerformanceDiagnosticsService({DiagnosticsLogger? logger})
    : _logger = logger ?? DiagnosticsLogService.instance,
      _enabled = logger != null || DiagnosticsLogService.instance.enabled;

  /// Shared instance wired to the app diagnostics log.
  static final instance = PerformanceDiagnosticsService();

  final DiagnosticsLogger _logger;
  final bool _enabled;

  // A frame slower than this is reported. 60fps is ~16.7ms and 120fps ~8.3ms,
  // so 32ms is ~2 dropped frames — sensitive enough to catch sustained sluggish
  // (not-fully-frozen) periods while still ignoring the odd hitch.
  static const _jankThreshold = Duration(milliseconds: 32);

  bool _started = false;

  /// Registers the frame-timings callback. Safe to call more than once.
  void start() {
    if (!_enabled || _started) {
      return;
    }
    _started = true;
    SchedulerBinding.instance.addTimingsCallback(handleTimings);
    _logger.info('perf.frame', 'monitor_started');
  }

  /// Processes [timings] and logs any janky frame.
  @visibleForTesting
  void handleTimings(List<FrameTiming> timings) {
    for (final timing in timings) {
      final build = timing.buildDuration;
      final raster = timing.rasterDuration;
      final total = timing.totalSpan;
      if (build < _jankThreshold && raster < _jankThreshold) {
        continue;
      }
      _logger.warning(
        'perf.frame',
        'jank',
        fields: {
          'buildMs': build.inMilliseconds,
          'rasterMs': raster.inMilliseconds,
          'totalMs': total.inMilliseconds,
          // The dominant phase points straight at the bottleneck thread.
          'bound': build >= raster ? 'ui' : 'raster',
        },
      );
    }
  }
}

/// Logs what decoding one terminal image cost, for
/// [terminalGraphicsDecodeObserver].
///
/// zlib inflation (`o=z`) runs synchronously on the UI thread before the async
/// decode, whose time is wall-clock, so the two durations show whether images
/// cause a hang. [imageId] is a protocol id, not user content: a repeated one
/// means the image was sent again. [reused] images came from the cache.
void logTerminalGraphicsDecode({
  required int payloadBytes,
  required int inflateMicros,
  required int decodeMicros,
  required bool compressed,
  required bool success,
  String? imageId,
  String? action,
  bool? reused,
}) => DiagnosticsLogService.instance.debug(
  'terminal.graphics',
  'decode',
  fields: {
    'payloadKiB': (payloadBytes / 1024).round(),
    'inflateMs': (inflateMicros / 1000).round(),
    'decodeMs': (decodeMicros / 1000).round(),
    'compressed': compressed,
    'success': success,
    'reused': reused ?? false,
    if (imageId != null && imageId.isNotEmpty) 'imageId': imageId,
    if (action != null && action.isNotEmpty) 'action': action,
  },
);
