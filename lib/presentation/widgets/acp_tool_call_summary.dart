import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../models/acp_timeline.dart';

final RegExp _whitespaceRun = RegExp(r'\s+');
final RegExp _trailingLinePattern = RegExp(r':\d+$');
final RegExp _hunkRange = RegExp(r'^@@ -\d+(?:,(\d+))? \+\d+(?:,(\d+))? @@');

const List<String> _subjectKeys = <String>[
  'command',
  'cmd',
  'file_path',
  'filePath',
  'path',
  'abs_path',
  'notebook_path',
  'url',
  'pattern',
  'query',
];

const List<String> _subjectKeyPrefixes = <String>[
  'command:',
  'cmd:',
  'file_path:',
  'filepath:',
  'path:',
  'abs_path:',
  'notebook_path:',
  'url:',
  'pattern:',
  'query:',
];

final Expando<({int additions, int deletions})> _diffStatsCache =
    Expando<({int additions, int deletions})>('ACP tool diff stats');

/// Extracts a concise single-line target or subject for [call]'s header,
/// returning `null` when nothing distinct from [AcpToolCall.title] is found.
String? acpToolCallCompactTarget(AcpToolCall call) {
  String? candidate;
  if (call.presentation case final AcpSearchToolPresentation search) {
    final pattern = search.pattern?.trim();
    if (pattern != null && pattern.isNotEmpty) {
      candidate = '/$pattern/';
    }
  }
  if (candidate == null) {
    final subject = call.subject?.trim();
    if (subject != null && subject.isNotEmpty) {
      candidate = subject;
    }
  }
  if (candidate == null && call.locations.isNotEmpty) {
    final location = call.locations.first;
    final path = location.path.trim();
    if (path.isNotEmpty) {
      candidate = location.line == null ? path : '$path:${location.line}';
    }
  }
  if (candidate == null && call.diffs.isNotEmpty) {
    final path = call.diffs.first.path.trim();
    if (path.isNotEmpty) {
      candidate = path;
    }
  }
  if (candidate == null && call.rawInput != null) {
    candidate = _extractRawInputTarget(call.rawInput!);
  }
  if (candidate == null) {
    final name = call.name?.trim();
    if (name != null && name.isNotEmpty && name != call.title) {
      candidate = name;
    }
  }
  if (candidate == null) return null;
  final collapsed = candidate.trim().replaceAll(_whitespaceRun, ' ');
  if (collapsed.isEmpty) return null;
  if (call.title.toLowerCase().contains(collapsed.toLowerCase())) {
    return null;
  }
  if (collapsed.length <= 96) return collapsed;
  var cut = 95;
  if (cut > 0 && _isHighSurrogate(collapsed.codeUnitAt(cut - 1))) {
    cut -= 1;
  }
  return '${collapsed.substring(0, cut)}…';
}

bool _isHighSurrogate(int codeUnit) => codeUnit >= 0xD800 && codeUnit <= 0xDBFF;

/// The text a header for [call] leads with, and the muted detail after it.
///
/// A host- or tool-provided reason says what the call is for, so it leads,
/// and the title (often the raw command) and the compact [target] become the
/// detail, minus any part that only repeats [shownBelow] (the command an
/// expanded body already prints). Without a reason the title leads and
/// [target] is the detail.
({String headline, String? detail, bool headlineIsReason})
acpToolCallHeaderText(
  AcpToolCall call, {
  required String? target,
  String? shownBelow,
}) {
  final reason = call.reason?.trim();
  if (reason == null || reason.isEmpty) {
    return (headline: call.title, detail: target, headlineIsReason: false);
  }
  final below = shownBelow?.trim().replaceAll(_whitespaceRun, ' ');
  bool repeatsBelow(String part) {
    if (below == null || below.isEmpty) return false;
    if (part == below) return true;
    // A compact target may be [below] cut short with an ellipsis.
    return part.endsWith('…') &&
        below.startsWith(part.substring(0, part.length - 1));
  }

  final title = call.title.trim().replaceAll(_whitespaceRun, ' ');
  final detail = [
    for (final part in [title, ?target])
      if (part.isNotEmpty && !repeatsBelow(part)) part,
  ].join(' · ');
  return (
    headline: reason,
    detail: detail.isEmpty ? null : detail,
    headlineIsReason: true,
  );
}

String? _extractRawInputTarget(String rawInput) {
  final trimmedInput = rawInput.trimLeft();
  if (trimmedInput.startsWith('{')) {
    try {
      final decoded = jsonDecode(trimmedInput);
      if (decoded is Map) {
        for (final key in _subjectKeys) {
          final value = decoded[key];
          if (value is String && value.trim().isNotEmpty) {
            return value.trim();
          }
          if (value is List &&
              value.isNotEmpty &&
              value.every((item) => item is String || item is num)) {
            return value.join(' ');
          }
        }
      }
    } on FormatException {
      // Fall through to line-based extraction for partial/YAML-like payloads.
    }
  }
  String? firstNonEmptyLine;
  for (final rawLine in LineSplitter.split(rawInput)) {
    var trimmed = rawLine.trim();
    if (trimmed.isEmpty) continue;
    if (trimmed.startsWith('- ')) {
      trimmed = trimmed.substring(2).trimLeft();
    }
    if (trimmed != '{' && trimmed != '}' && trimmed != '[' && trimmed != ']') {
      firstNonEmptyLine ??= trimmed;
    }
    final normalized = _stripLeadingKeyQuotes(trimmed);
    final lower = normalized.toLowerCase();
    for (final prefix in _subjectKeyPrefixes) {
      if (!lower.startsWith(prefix)) continue;
      var value = normalized.substring(prefix.length).trim();
      if (value.endsWith(',') &&
          !value.startsWith('"') &&
          !value.startsWith("'")) {
        value = value.substring(0, value.length - 1).trimRight();
      } else if (value.endsWith(',')) {
        value = value.substring(0, value.length - 1).trimRight();
      }
      if (value.length >= 2 &&
          ((value.startsWith('"') && value.endsWith('"')) ||
              (value.startsWith("'") && value.endsWith("'")))) {
        value = value.substring(1, value.length - 1).trim();
      }
      if (value.isNotEmpty) {
        return value;
      }
    }
  }
  return firstNonEmptyLine;
}

String _stripLeadingKeyQuotes(String line) {
  final colon = line.indexOf(':');
  if (colon <= 2) return line;
  final key = line.substring(0, colon).trim();
  if ((key.startsWith('"') && key.endsWith('"')) ||
      (key.startsWith("'") && key.endsWith("'"))) {
    return '${key.substring(1, key.length - 1)}${line.substring(colon)}';
  }
  return line;
}

/// Counts actual added and deleted lines across [call]'s unified diffs,
/// memoized per [AcpToolCall] instance.
({int additions, int deletions}) acpToolCallDiffStats(AcpToolCall call) {
  if (call.diffs.isEmpty) {
    if (call.presentation case final AcpEditToolPresentation edit
        when edit.addedLines > 0 || edit.removedLines > 0) {
      return (additions: edit.addedLines, deletions: edit.removedLines);
    }
    return (additions: 0, deletions: 0);
  }
  final cached = _diffStatsCache[call];
  if (cached != null) return cached;

  var additions = 0;
  var deletions = 0;
  for (final diff in call.diffs) {
    if (diff.fastLineCounts case final counts?) {
      additions += counts.added;
      deletions += counts.removed;
      continue;
    }
    if (diff.unifiedDiff.isEmpty) continue;
    var inHunk = false;
    int? oldLeft;
    int? newLeft;
    for (final line in LineSplitter.split(diff.unifiedDiff)) {
      if (line.startsWith('@@')) {
        final match = _hunkRange.firstMatch(line);
        inHunk = true;
        oldLeft = match == null ? null : int.parse(match.group(1) ?? '1');
        newLeft = match == null ? null : int.parse(match.group(2) ?? '1');
        continue;
      }
      final counted = oldLeft != null && newLeft != null;
      if (inHunk && counted && oldLeft <= 0 && newLeft <= 0) {
        inHunk = false;
      }
      if (inHunk && (counted || !line.startsWith('diff '))) {
        if (line.startsWith('+')) {
          additions += 1;
          if (counted) newLeft = newLeft - 1;
        } else if (line.startsWith('-')) {
          deletions += 1;
          if (counted) oldLeft = oldLeft - 1;
        } else if (counted && !line.startsWith(r'\')) {
          oldLeft = oldLeft - 1;
          newLeft = newLeft - 1;
        }
        continue;
      }
      inHunk = false;
      if (line.startsWith('+++') ||
          line.startsWith('---') ||
          line.startsWith('diff ') ||
          line.startsWith('index ')) {
        continue;
      }
      if (line.startsWith('+')) {
        additions += 1;
      } else if (line.startsWith('-')) {
        deletions += 1;
      }
    }
  }
  final stats = (additions: additions, deletions: deletions);
  _diffStatsCache[call] = stats;
  return stats;
}

/// Formats [additions] and [deletions] as a compact `+N -M` tally, or `null`
/// when both counts are zero.
String? acpFormatDiffTally({required int additions, required int deletions}) {
  if (additions <= 0 && deletions <= 0) return null;
  if (additions > 0 && deletions > 0) return '+$additions -$deletions';
  if (additions > 0) return '+$additions';
  return '-$deletions';
}

/// Aggregated status, diff stats, and display summary for a contiguous group
/// of ACP tool calls.
@immutable
final class AcpToolGroupSummary {
  /// Creates a summary for a group of tool calls.
  const AcpToolGroupSummary({
    required this.totalCount,
    required this.completedCount,
    required this.runningCount,
    required this.pendingCount,
    required this.failedCount,
    required this.cancelledCount,
    required this.totalAdditions,
    required this.totalDeletions,
    required this.additionalActiveCount,
    required this.headline,
    required this.semanticsLabel,
    this.pausedCount = 0,
    this.activeCall,
    this.detail,
  });

  /// Total number of tool calls in the group.
  final int totalCount;

  /// Number of completed tool calls.
  final int completedCount;

  /// Number of currently running tool calls.
  final int runningCount;

  /// Number of pending tool calls.
  final int pendingCount;

  /// Number of paused tool calls (ACP v2).
  final int pausedCount;

  /// Number of failed tool calls.
  final int failedCount;

  /// Number of cancelled tool calls.
  final int cancelledCount;

  /// Total added diff lines across all tool calls in the group.
  final int totalAdditions;

  /// Total deleted diff lines across all tool calls in the group.
  final int totalDeletions;

  /// Number of active (running or pending) calls beyond [activeCall].
  final int additionalActiveCount;

  /// Short headline describing the group (e.g. `4 reads` or `6 tools`).
  final String headline;

  /// Screen-reader description combining headline, detail, and status.
  final String semanticsLabel;

  /// First running call, or first pending call when none are running.
  final AcpToolCall? activeCall;

  /// Secondary summary detail (targets for homogeneous groups, kind counts for
  /// mixed groups), or `null` when unavailable.
  final String? detail;

  /// Whether at least one tool call in the group is running.
  bool get isRunning => runningCount > 0;

  /// Whether no tool calls are running and at least one is paused.
  bool get isPaused => runningCount == 0 && pausedCount > 0;

  /// Whether no tool calls are running and at least one is pending.
  bool get isPending => runningCount == 0 && pendingCount > 0;

  /// Whether at least one tool call in the group is running, paused, or
  /// pending.
  bool get isActive => isRunning || isPaused || isPending;

  /// Whether at least one tool call in the group failed.
  bool get hasFailures => failedCount > 0;

  /// Whether every tool call in the group was cancelled.
  bool get allCancelled => cancelledCount == totalCount && totalCount > 0;

  /// Number of calls that have finished (completed, failed, or cancelled).
  int get settledCount => completedCount + failedCount + cancelledCount;

  /// Formatted diff tally (`+N -M`), or `null` when no diffs contain changes.
  String? get diffTally =>
      acpFormatDiffTally(additions: totalAdditions, deletions: totalDeletions);
}

/// Summarizes a run of [entries] into counts, diff totals, and display copy.
AcpToolGroupSummary acpSummarizeToolCallGroup(List<AcpToolCallEntry> entries) {
  if (entries.isEmpty) {
    return const AcpToolGroupSummary(
      totalCount: 0,
      completedCount: 0,
      runningCount: 0,
      pendingCount: 0,
      failedCount: 0,
      cancelledCount: 0,
      totalAdditions: 0,
      totalDeletions: 0,
      additionalActiveCount: 0,
      headline: '0 tools',
      semanticsLabel: '0 tools',
    );
  }

  var completedCount = 0;
  var runningCount = 0;
  var pausedCount = 0;
  var pendingCount = 0;
  var failedCount = 0;
  var cancelledCount = 0;
  var totalAdditions = 0;
  var totalDeletions = 0;
  AcpToolCall? firstRunningCall;
  AcpToolCall? firstPausedCall;
  AcpToolCall? firstPendingCall;
  final kindCounts = <AcpToolKind, int>{};

  for (final entry in entries) {
    final call = entry.toolCall;
    switch (call.status) {
      case AcpToolStatus.completed:
        completedCount += 1;
      case AcpToolStatus.running:
        runningCount += 1;
        firstRunningCall ??= call;
      case AcpToolStatus.paused:
        pausedCount += 1;
        firstPausedCall ??= call;
      case AcpToolStatus.pending:
        pendingCount += 1;
        firstPendingCall ??= call;
      case AcpToolStatus.failed:
        failedCount += 1;
      case AcpToolStatus.cancelled:
        cancelledCount += 1;
    }
    kindCounts[call.kind] = (kindCounts[call.kind] ?? 0) + 1;
    final stats = acpToolCallDiffStats(call);
    totalAdditions += stats.additions;
    totalDeletions += stats.deletions;
  }

  final totalCount = entries.length;
  final String headline;
  final String? detail;

  if (kindCounts.length == 1) {
    final kind = kindCounts.keys.single;
    headline = _homogeneousHeadline(kind, totalCount);
    detail = _homogeneousDetail(entries);
  } else {
    headline = '$totalCount tools';
    detail = _mixedDetail(kindCounts);
  }

  final settledCount = completedCount + failedCount + cancelledCount;
  final activeCount = runningCount + pausedCount + pendingCount;
  final semanticsParts = <String>[
    if (detail != null) '$headline: $detail' else headline,
    if (activeCount > 0) '$settledCount of $totalCount complete',
    if (pausedCount > 0 && runningCount == 0) '$pausedCount paused',
    if (failedCount > 0) '$failedCount failed',
    if (cancelledCount == totalCount)
      'cancelled'
    else if (cancelledCount > 0 && activeCount == 0)
      '$cancelledCount cancelled',
  ];

  return AcpToolGroupSummary(
    totalCount: totalCount,
    completedCount: completedCount,
    runningCount: runningCount,
    pausedCount: pausedCount,
    pendingCount: pendingCount,
    failedCount: failedCount,
    cancelledCount: cancelledCount,
    totalAdditions: totalAdditions,
    totalDeletions: totalDeletions,
    additionalActiveCount: math.max(0, activeCount - 1),
    headline: headline,
    semanticsLabel: semanticsParts.join(', '),
    activeCall: firstRunningCall ?? firstPausedCall ?? firstPendingCall,
    detail: detail,
  );
}

String _homogeneousHeadline(AcpToolKind kind, int count) => switch (kind) {
  AcpToolKind.read => count == 1 ? '1 read' : '$count reads',
  AcpToolKind.edit => count == 1 ? '1 edit' : '$count edits',
  AcpToolKind.delete => count == 1 ? '1 delete' : '$count deletes',
  AcpToolKind.move => count == 1 ? '1 move' : '$count moves',
  AcpToolKind.search => count == 1 ? '1 search' : '$count searches',
  AcpToolKind.execute => count == 1 ? '1 command' : '$count commands',
  AcpToolKind.fetch => count == 1 ? '1 fetch' : '$count fetches',
  AcpToolKind.think => count == 1 ? '1 thought' : '$count thoughts',
  AcpToolKind.switchMode =>
    count == 1 ? '1 mode switch' : '$count mode switches',
  AcpToolKind.other => count == 1 ? '1 tool call' : '$count tool calls',
};

String? _homogeneousDetail(List<AcpToolCallEntry> entries) {
  final targets = <String>{};
  for (final entry in entries) {
    final call = entry.toolCall;
    final raw =
        acpToolCallCompactTarget(call) ??
        _firstNonEmpty(call.locations.firstOrNull?.path) ??
        _firstNonEmpty(call.diffs.firstOrNull?.path);
    if (raw == null) continue;
    final shortened = _shortGroupTarget(raw);
    if (shortened.isNotEmpty) {
      targets.add(shortened);
    }
  }
  if (targets.isEmpty) return null;
  if (targets.length <= 2) return targets.join(', ');
  return '${targets.take(2).join(', ')}, +${targets.length - 2}';
}

String? _firstNonEmpty(String? value) {
  final trimmed = value?.trim();
  return (trimmed == null || trimmed.isEmpty) ? null : trimmed;
}

String _shortGroupTarget(String target) {
  var cleaned = target.trim();
  if (!cleaned.contains(' ') &&
      cleaned.contains('/') &&
      !cleaned.startsWith('http://') &&
      !cleaned.startsWith('https://')) {
    final segments = cleaned
        .split('/')
        .where((segment) => segment.isNotEmpty)
        .toList();
    if (segments.isNotEmpty) {
      cleaned = segments.last.replaceFirst(_trailingLinePattern, '');
    }
  }
  return cleaned;
}

String _mixedDetail(Map<AcpToolKind, int> kindCounts) {
  final sorted = kindCounts.entries.toList()
    ..sort((a, b) {
      final byCount = b.value.compareTo(a.value);
      return byCount != 0 ? byCount : a.key.index.compareTo(b.key.index);
    });
  final shown = [
    for (final entry in sorted.take(3))
      '${entry.value} ${_kindLabel(entry.key)}',
  ].join(', ');
  return sorted.length > 3 ? '$shown, …' : shown;
}

String _kindLabel(AcpToolKind kind) => switch (kind) {
  AcpToolKind.read => 'read',
  AcpToolKind.edit => 'edit',
  AcpToolKind.delete => 'delete',
  AcpToolKind.move => 'move',
  AcpToolKind.search => 'search',
  AcpToolKind.execute => 'run',
  AcpToolKind.fetch => 'fetch',
  AcpToolKind.think => 'think',
  AcpToolKind.switchMode => 'mode',
  AcpToolKind.other => 'other',
};
