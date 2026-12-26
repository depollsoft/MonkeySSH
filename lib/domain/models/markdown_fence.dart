import 'dart:math' as math;

/// A backtick code fence that no line of [text] can close.
String markdownFenceFor(String text) {
  final longestRun = RegExp('`+')
      .allMatches(text)
      .fold<int>(
        0,
        (longest, match) => math.max(longest, match.end - match.start),
      );
  return '`' * math.max(3, longestRun + 1);
}
