import 'acp_updates.dart';

/// Longest subject line kept for a permission prompt.
const kAcpToolSubjectMaxCharacters = 160;

/// Raw-input keys that name what a tool acts on, most specific first.
///
/// ACP leaves `rawInput` opaque, but adapters converge on these names for the
/// command, file, or URL a tool targets.
const _subjectKeys = <String>[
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

/// Returns a one-line description of what [toolCall] acts on, such as the
/// command it runs or the file it edits, or `null` when nothing is evident.
///
/// Prefers an explicit command or path in `rawInput`, then a diff's path, then
/// the first reported location. The result is for on-screen context only and
/// must never be logged.
String? acpToolCallSubject(AcpToolCallUpdate toolCall) {
  final raw = acpToolCallFullSubject(toolCall);
  if (raw == null) return null;
  final firstLine = raw
      .split('\n')
      .map((line) => line.trim())
      .firstWhere((line) => line.isNotEmpty, orElse: () => '');
  if (firstLine.isEmpty) return null;
  final collapsed = firstLine.replaceAll(RegExp(r'\s+'), ' ');
  final multiline = raw.contains('\n');
  if (collapsed.length > kAcpToolSubjectMaxCharacters) {
    var end = kAcpToolSubjectMaxCharacters - 1;
    // Never cut an emoji in half.
    if ((collapsed.codeUnitAt(end - 1) & 0xFC00) == 0xD800) end--;
    return '${collapsed.substring(0, end)}…';
  }
  return multiline ? '$collapsed …' : collapsed;
}

/// Returns the unabridged command, path, or query that [toolCall] acts on,
/// preserving newlines and full length for on-demand permission inspection.
///
/// Shown in the expanded permission card only; never logged.
String? acpToolCallFullSubject(AcpToolCallUpdate toolCall) {
  final rawInput = toolCall.rawInput;
  if (rawInput is Map) {
    for (final key in _subjectKeys) {
      final subject = _rawSubjectText(rawInput[key]);
      if (subject != null) return subject;
    }
  }
  for (final content in toolCall.content ?? const <AcpToolContent>[]) {
    if (content is AcpToolDiff) {
      final subject = _rawSubjectText(content.path);
      if (subject != null) return subject;
    }
  }
  final locations = toolCall.locations ?? const <AcpToolLocation>[];
  if (locations.isNotEmpty) {
    final location = locations.first;
    final line = location.line;
    return _rawSubjectText(
      line == null ? location.path : '${location.path}:$line',
    );
  }
  return null;
}

String? _rawSubjectText(Object? value) {
  final String text;
  if (value is String) {
    text = value;
  } else if (value is List && value.isNotEmpty && value.every(_isScalar)) {
    text = value.join(' ');
  } else {
    return null;
  }
  final trimmed = text.trim();
  return trimmed.isEmpty ? null : trimmed;
}

bool _isScalar(Object? value) => value is String || value is num;
