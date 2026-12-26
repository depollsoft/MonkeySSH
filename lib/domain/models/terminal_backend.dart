import 'package:flutter/foundation.dart';

/// Output from a backend-scoped client command.
@immutable
class TerminalClientCommandResult {
  /// Creates a client command result.
  const TerminalClientCommandResult({
    required this.output,
    this.exitCode,
    this.timedOut = false,
  });

  /// Combined output returned by the backend.
  final String output;

  /// Remote process exit code when the backend can report one.
  final int? exitCode;

  /// Whether the command reached its timeout before exiting.
  final bool timedOut;

  /// Whether the command reported a successful exit.
  bool get succeeded => !timedOut && (exitCode == null || exitCode == 0);
}

/// Returns [value] trimmed, or null when it is null or blank.
String? trimmedOrNull(String? value) {
  final trimmed = value?.trim();
  return trimmed == null || trimmed.isEmpty ? null : trimmed;
}
