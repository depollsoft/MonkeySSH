import 'package:flutter/foundation.dart';
import 'package:monkeyssh/domain/services/telemetry_service.dart';

/// Recorded analytics event from [FakeTelemetryAnalyticsClient].
class RecordedTelemetryEvent {
  const RecordedTelemetryEvent({required this.name, required this.parameters});

  final String name;

  final Map<String, Object> parameters;
}

/// Recorded error from [FakeTelemetryCrashReporter].
class RecordedTelemetryError {
  const RecordedTelemetryError({
    required this.error,
    required this.stackTrace,
    required this.fatal,
    required this.keys,
  });

  final Object error;

  final StackTrace stackTrace;

  final bool fatal;

  /// Snapshot of custom keys set when the error was recorded.
  final Map<String, Object> keys;

  /// Convenience getter for sanitized telemetry error reasons.
  String get reason => (error as SanitizedTelemetryError).reason;
}

/// Recording in-memory [TelemetryAnalyticsClient] for tests.
class FakeTelemetryAnalyticsClient implements TelemetryAnalyticsClient {
  final List<RecordedTelemetryEvent> events = <RecordedTelemetryEvent>[];

  final List<bool> collectionUpdates = <bool>[];

  /// Most recent collection state, if updated.
  bool? collectionEnabled;

  int resetCount = 0;

  @override
  Future<void> logEvent({
    required String name,
    required Map<String, Object> parameters,
  }) async {
    events.add(RecordedTelemetryEvent(name: name, parameters: parameters));
  }

  @override
  Future<void> resetAnalyticsData() async {
    resetCount += 1;
  }

  @override
  Future<void> setCollectionEnabled({required bool enabled}) async {
    collectionUpdates.add(enabled);
    collectionEnabled = enabled;
  }
}

/// Recording in-memory [TelemetryCrashReporter] for tests.
class FakeTelemetryCrashReporter implements TelemetryCrashReporter {
  final List<RecordedTelemetryError> recordedErrors =
      <RecordedTelemetryError>[];

  final List<FlutterErrorDetails> recordedFlutterErrors =
      <FlutterErrorDetails>[];

  /// Latest custom keys set via [setCustomKey].
  final Map<String, Object> customKeys = <String, Object>{};

  /// Most recent collection state, if updated.
  bool? collectionEnabled;

  int deleteUnsentReportsCount = 0;

  @override
  Future<void> deleteUnsentReports() async {
    deleteUnsentReportsCount += 1;
  }

  @override
  Future<void> recordError(
    Object error,
    StackTrace stackTrace, {
    required bool fatal,
  }) async {
    recordedErrors.add(
      RecordedTelemetryError(
        error: error,
        stackTrace: stackTrace,
        fatal: fatal,
        keys: Map<String, Object>.of(customKeys),
      ),
    );
  }

  @override
  Future<void> recordFlutterError(FlutterErrorDetails details) async {
    recordedFlutterErrors.add(details);
  }

  @override
  Future<void> setCollectionEnabled({required bool enabled}) async {
    collectionEnabled = enabled;
  }

  @override
  Future<void> setCustomKey(String key, Object value) async {
    customKeys[key] = value;
  }
}
