/// Extracts typed [AcpToolPresentation] models, subjects, and synthesized
/// diffs from domain [d.AcpToolCallEntry] payloads.
///
/// Pure, bounded, allocation-conscious helpers invoked by
/// `acp_timeline_mapper.dart`. Tool inputs, outputs, paths, commands, and
/// search results are user content: nothing here logs or persists them.
library;

import 'dart:convert';
import 'dart:math' as math;

import '../../domain/models/acp_background_work.dart'
    show AcpBackgroundCommandFacts;
import '../../domain/models/acp_timeline.dart' as d;
import '../../domain/models/acp_tool_meta.dart';
import '../../domain/models/acp_tool_subject.dart';
import '../widgets/syntax_highlight_language.dart';
import 'acp_timeline.dart';
import 'acp_timeline_mapper.dart' show countAcpUnifiedDiffLines;

/// Maximum number of structured search matches surfaced per tool call.
const int kAcpMaxSearchMatches = 200;

/// Maximum number of batched progress items surfaced per tool call.
const int kAcpMaxBatchItems = 64;

/// Maximum number of key-value fields surfaced in generic tool presentations.
const int kAcpMaxStructuredFields = 32;

/// Maximum characters kept for one structured field value.
const int kAcpMaxFieldValueChars = 2048;

/// Maximum characters retained for a host- or tool-provided tool call reason.
const int kAcpMaxReasonChars = 400;

/// Maximum characters of a JSON string decoded for structured extraction.
const int _kMaxJsonDecodeChars = 256 * 1024;

final _whitespaceRun = RegExp(r'\s+');

const _metaReasonKeys = <String>[
  'reason',
  'explanation',
  'justification',
  'description',
  'toolSummary',
  'tool_summary',
  'purpose',
  'rationale',
  'intent',
  'summary',
];

const _inputReasonKeys = <String>[
  'reason',
  'justification',
  'explanation',
  'toolSummary',
  'tool_summary',
  'description',
  'purpose',
  'rationale',
  'intent',
  'summary',
];

const _ambiguousInputReasonKeys = <String>{'description', 'summary'};

const _allReasonKeyLowerSet = <String>{
  'reason',
  'justification',
  'explanation',
  'toolsummary',
  'tool_summary',
  'description',
  'purpose',
  'rationale',
  'intent',
  'summary',
};

final _expandoSynthesizedDiffs =
    Expando<
      ({
        List<AcpDiff> diffs,
        String? locationPath,
        AcpToolKind kind,
        String? toolName,
      })
    >('ACP synthesized rawInput diffs');

const _pathKeys = <String>{
  'file_path',
  'filepath',
  'path',
  'image_path',
  'imagepath',
  'abs_path',
  'notebook_path',
  'target_file',
  'filename',
  'cwd',
  'workdir',
  'working_directory',
  'workingdirectory',
  'directory',
  'dir',
  'uri',
};

const _commandToolNames = <String>{
  'bash',
  'shell',
  'sh',
  'zsh',
  'run_command',
  'exec_command',
  'run_shell_command',
  'execute_command',
  'terminal',
  'powershell',
  'cmd',
  'command',
  'local_shell',
};

const _writeToolNames = <String>{
  'write',
  'write_file',
  'create_file',
  'file_write',
  'create',
  'write_text_file',
  'write_to_file',
};

const _imageViewToolNames = <String>{
  'view_image',
  'viewimage',
  'read_image',
  'readimage',
  'view_local_image',
};

const _readToolNames = <String>{
  'read',
  'read_file',
  'view',
  'view_file',
  ..._imageViewToolNames,
  'read_text_file',
  'cat',
};

/// Whether [title] explicitly identifies an image-viewing tool call.
bool isExplicitAcpImageViewTitle(String? title) {
  final normalized = title?.trim().toLowerCase();
  if (normalized == null || normalized.isEmpty) return false;
  return normalized == 'view image' || normalized.startsWith('view image ');
}

/// Whether [entry] (with resolved [toolName]) explicitly represents an
/// image-viewing tool call.
bool isExplicitAcpImageViewTool(d.AcpToolCallEntry entry, String? toolName) {
  final normalized = toolName?.trim().toLowerCase();
  if (normalized != null && _imageViewToolNames.contains(normalized)) {
    return true;
  }
  return isExplicitAcpImageViewTitle(entry.title);
}

const _searchToolNames = <String>{
  'grep',
  'glob',
  'ripgrep',
  'rg',
  'find_files',
  'search',
  'code_search',
  'grep_search',
  'find_by_name',
  'list_dir',
  'find',
};

const _fetchToolNames = <String>{
  'webfetch',
  'web_fetch',
  'websearch',
  'web_search',
  'fetch',
  'http_get',
  'search_web',
};

final _markdownFenceLine = RegExp('^```', multiLine: true);
final _markdownHeadingLine = RegExp(r'^#{1,6}\s', multiLine: true);
final _markdownQuoteLine = RegExp(r'^>\s', multiLine: true);
final _markdownListLine = RegExp(r'^\s*(?:[-*+]|\d+\.)\s+', multiLine: true);
final _markdownInlineLink = RegExp(r'\[[^\]]+\]\([^)]+\)');
final _markdownInlineCode = RegExp('`[^`]+`');
final _markdownTableLine = RegExp(r'^\|.+\|$', multiLine: true);

final _hunkRange = RegExp(r'^@@ -\d+(?:,(\d+))? \+\d+(?:,(\d+))? @@');

final _numberedLinePattern = RegExp(r'^\s*(\d+)(?:→|\t)(.*)$');
final _grepMatchPattern = RegExp(r'^([^\s:][^:]*):(\d+)(?::\d+)?:(.*)$');
final _grepPathLinePattern = RegExp(r'^([^\s:][^:]*):(\d+)$');

/// Resolves the machine-readable tool name for [entry], falling back to
/// top-level or provider-namespaced `_meta` tool names.
String? resolveAcpToolName(d.AcpToolCallEntry entry) {
  final explicit = entry.name?.trim();
  if (explicit != null && explicit.isNotEmpty) return explicit;
  return acpMetaToolName(entry.meta);
}

/// Decodes [value] when it is a bounded JSON object or array string, returning
/// the original value otherwise.
Object? decodeJsonToolPayload(Object? value) {
  if (value is! String) return value;
  final trimmed = value.trim();
  if (trimmed.length > _kMaxJsonDecodeChars) return value;
  if (!((trimmed.startsWith('{') && trimmed.endsWith('}')) ||
      (trimmed.startsWith('[') && trimmed.endsWith(']')))) {
    return value;
  }
  try {
    return jsonDecode(trimmed);
  } on FormatException {
    return value;
  }
}

/// Returns [value] as a `Map<String, Object?>` (decoding JSON strings if
/// needed), or `null` when it is not a map.
Map<String, Object?>? asToolJsonMap(Object? value) {
  final decoded = decodeJsonToolPayload(value);
  if (decoded is! Map) return null;
  if (decoded is Map<String, Object?>) return decoded;
  return <String, Object?>{
    for (final entry in decoded.entries) entry.key.toString(): entry.value,
  };
}

/// Extracts a concise, single-line subject (command, file path, search
/// pattern, URL) for [entry] from structured input, diffs, or locations.
String? extractAcpToolSubject(
  d.AcpToolCallEntry entry, {
  required Map<String, Object?>? inputMap,
  required List<AcpDiff> diffs,
  required String title,
  List<AcpDisplayTerminal> displayTerminals = const [],
}) {
  final candidate =
      _subjectFromInput(inputMap) ??
      (displayTerminals.isNotEmpty
          ? _normalizeSubject(displayTerminals.first.command)
          : null) ??
      (diffs.isNotEmpty ? _normalizeSubject(diffs.first.path) : null) ??
      (entry.locations.isNotEmpty
          ? _normalizeSubject(
              entry.locations.first.line == null
                  ? entry.locations.first.path
                  : '${entry.locations.first.path}:${entry.locations.first.line}',
            )
          : null);
  if (candidate == null || candidate == title.trim()) return null;
  return candidate;
}

String? _subjectFromInput(
  Map<String, Object?>? inputMap, {
  bool allowDescriptionFallback = false,
}) {
  if (inputMap == null) return null;
  final command = _extractCommandLine(inputMap);
  if (command != null) return _normalizeSubject(command);
  const keys = <String>[
    'file_path',
    'filePath',
    'path',
    'Path',
    'image_path',
    'imagePath',
    'abs_path',
    'notebook_path',
    'target_file',
    'filename',
    'url',
    'uri',
    'pattern',
    'query',
    'glob',
  ];
  for (final key in keys) {
    final normalized = _normalizeSubject(inputMap[key]);
    if (normalized != null) return normalized;
  }
  if (allowDescriptionFallback) {
    return _normalizeSubject(inputMap['description']);
  }
  return null;
}

/// Extracts an optional host- or tool-provided human-readable reason or intent
/// for [entry], deduplicated against [title] and [subject].
///
/// Priority order:
/// 1. Top-level `tool_call` / `tool_call_update` reason field (`reason`,
///    `explanation`, `justification`, `description`).
/// 2. `_meta` top-level and provider-namespaced reason fields.
/// 3. `rawInput` reason fields (`reason`, `justification`, `explanation`,
///    `toolSummary`/`tool_summary`, `description`, `purpose`, `rationale`,
///    `intent`, `summary`), avoiding long/code-fenced body fields such as
///    issue descriptions on non-command tools.
///
/// Returns both the resolved [reason] and the exact [consumedInputKey] when
/// sourced from [inputMap], so structured detail views avoid duplicating it.
({String? reason, String? consumedInputKey}) extractAcpToolReason(
  d.AcpToolCallEntry entry, {
  required Map<String, Object?>? inputMap,
  required AcpToolKind kind,
  required String? toolName,
  required String title,
  required String? subject,
}) {
  // 1. Top-level ACP tool_call / tool_call_update reason field.
  final topLevel = _normalizeReason(entry.reason);
  if (topLevel != null &&
      !_isDuplicateReason(topLevel, title: title, subject: subject)) {
    return (reason: topLevel, consumedInputKey: null);
  }

  // 2. `_meta` top-level keys, then any provider namespace in `_meta`.
  if (entry.meta.isNotEmpty) {
    final fromMeta = _firstReasonFromMap(
      entry.meta,
      _metaReasonKeys,
      title: title,
      subject: subject,
    );
    if (fromMeta != null) {
      return (reason: fromMeta.reason, consumedInputKey: null);
    }
    for (final MapEntry(value: nested) in acpProviderToolMetaNamespaces(
      entry.meta,
    )) {
      final fromNested = _firstReasonFromMap(
        nested,
        _metaReasonKeys,
        title: title,
        subject: subject,
      );
      if (fromNested != null) {
        return (reason: fromNested.reason, consumedInputKey: null);
      }
    }
  }

  // 3. `rawInput` reason/intent keys.
  if (inputMap != null && inputMap.isNotEmpty) {
    final normalizedName = toolName?.trim().toLowerCase() ?? '';
    final isCommandTool =
        kind == AcpToolKind.execute ||
        _commandToolNames.contains(normalizedName) ||
        _extractCommandLine(inputMap) != null;
    final fromInput = _firstReasonFromMap(
      inputMap,
      _inputReasonKeys,
      title: title,
      subject: subject,
      guardAmbiguousLongValues: !isCommandTool,
    );
    if (fromInput != null) {
      return (reason: fromInput.reason, consumedInputKey: fromInput.key);
    }
  }

  return (reason: null, consumedInputKey: null);
}

({String reason, String key})? _firstReasonFromMap(
  Map<String, Object?> map,
  List<String> priorityKeys, {
  required String title,
  required String? subject,
  bool guardAmbiguousLongValues = false,
}) {
  final lowerToActual = <String, String>{};
  for (final key in map.keys) {
    lowerToActual.putIfAbsent(key.toLowerCase(), () => key);
  }
  for (final key in priorityKeys) {
    final actualKey = map.containsKey(key)
        ? key
        : lowerToActual[key.toLowerCase()];
    if (actualKey == null) continue;
    final rejectLongOrCodeLike =
        guardAmbiguousLongValues &&
        _ambiguousInputReasonKeys.contains(key.toLowerCase());
    final candidate = _normalizeReason(
      map[actualKey],
      rejectLongOrCodeLike: rejectLongOrCodeLike,
    );
    if (candidate == null) continue;
    if (_isDuplicateReason(candidate, title: title, subject: subject)) continue;
    return (reason: candidate, key: actualKey);
  }
  return null;
}

String? _normalizeReason(Object? value, {bool rejectLongOrCodeLike = false}) {
  if (value is! String) return null;
  final trimmed = value.trim();
  if (trimmed.isEmpty) return null;
  if (rejectLongOrCodeLike &&
      (trimmed.length > kAcpMaxReasonChars || trimmed.contains('```'))) {
    return null;
  }
  final collapsed = trimmed.replaceAll(_whitespaceRun, ' ').trim();
  if (collapsed.isEmpty) return null;
  return _boundText(collapsed, kAcpMaxReasonChars);
}

bool _isDuplicateReason(
  String candidate, {
  required String title,
  required String? subject,
}) {
  final normalizedCandidate = candidate.toLowerCase();
  final normalizedTitle = title
      .trim()
      .replaceAll(_whitespaceRun, ' ')
      .toLowerCase();
  if (normalizedTitle.isNotEmpty &&
      (normalizedTitle == normalizedCandidate ||
          normalizedTitle.contains(normalizedCandidate))) {
    return true;
  }
  final normalizedSubject = subject
      ?.trim()
      .replaceAll(_whitespaceRun, ' ')
      .toLowerCase();
  if (normalizedSubject != null &&
      normalizedSubject.isNotEmpty &&
      normalizedSubject == normalizedCandidate) {
    return true;
  }
  return false;
}

String? _normalizeSubject(Object? value) {
  final String text;
  if (value is String) {
    text = value;
  } else if (value is List && value.isNotEmpty && value.every(_isScalar)) {
    text = value.join(' ');
  } else {
    return null;
  }
  final firstLine = text
      .split('\n')
      .map((line) => line.trim())
      .firstWhere((line) => line.isNotEmpty, orElse: () => '');
  if (firstLine.isEmpty) return null;
  final collapsed = firstLine.replaceAll(RegExp(r'\s+'), ' ');
  final multiline = text.trim().contains('\n');
  if (collapsed.length > kAcpToolSubjectMaxCharacters) {
    return '${collapsed.substring(0, kAcpToolSubjectMaxCharacters - 1)}…';
  }
  return multiline ? '$collapsed …' : collapsed;
}

bool _isScalar(Object? value) => value is String || value is num;

/// Parses one or more unified diffs (including multi-file `diff --git` and
/// Codex `*** Update File:` patches) from textual tool output.
List<AcpDiff> extractAcpDiffsFromText(String output) {
  final codexDiffs = _parseCodexPatch(output);
  if (codexDiffs.isNotEmpty) return codexDiffs;

  if (!RegExp(r'^@@\s', multiLine: true).hasMatch(output) ||
      !RegExp(r'^---\s', multiLine: true).hasMatch(output) ||
      !RegExp(r'^\+\+\+\s', multiLine: true).hasMatch(output)) {
    return const <AcpDiff>[];
  }

  final gitDiffStarts = RegExp(
    r'^diff --git\s+',
    multiLine: true,
  ).allMatches(output).map((match) => match.start).toList(growable: false);
  if (gitDiffStarts.length > 1) {
    final diffs = <AcpDiff>[];
    for (var i = 0; i < gitDiffStarts.length; i++) {
      final start = gitDiffStarts[i];
      final end = i + 1 < gitDiffStarts.length
          ? gitDiffStarts[i + 1]
          : output.length;
      final section = output.substring(start, end).trimRight();
      final diff = _singleUnifiedDiff(section);
      if (diff != null) diffs.add(diff);
    }
    if (diffs.isNotEmpty) return diffs;
  }

  // Split multiple consecutive `--- ... / +++ ...` file diffs when no
  // `diff --git` header is present.
  final fileHeaderStarts = RegExp(
    r'^---\s+.+\r?\n\+\+\+\s+.+$',
    multiLine: true,
  ).allMatches(output).map((match) => match.start).toList(growable: false);
  if (fileHeaderStarts.length > 1) {
    final diffs = <AcpDiff>[];
    for (var i = 0; i < fileHeaderStarts.length; i++) {
      final start = fileHeaderStarts[i];
      final end = i + 1 < fileHeaderStarts.length
          ? fileHeaderStarts[i + 1]
          : output.length;
      final section = output.substring(start, end).trimRight();
      final diff = _singleUnifiedDiff(section);
      if (diff != null) diffs.add(diff);
    }
    if (diffs.isNotEmpty) return diffs;
  }

  final single = _singleUnifiedDiff(output);
  return single == null ? const <AcpDiff>[] : <AcpDiff>[single];
}

/// What [output] says before the first of [diffs], which
/// [extractAcpDiffsFromText] found in it, or an empty string. A single unified
/// diff holds the whole output, so nothing is before it.
String textBeforeAcpDiffs(String output, List<AcpDiff> diffs) {
  var start = output.indexOf(diffs.first.unifiedDiff);
  if (start < 0) {
    // A Codex patch is rewritten as unified diffs.
    start = output.indexOf(_codexPatchStart);
  }
  return start <= 0 ? '' : output.substring(0, start).trimRight();
}

/// Whether the output contains a Codex patch header, possibly after prose.
bool hasAcpCodexPatchHeader(String output) => _codexPatchStart.hasMatch(output);

final _codexPatchStart = RegExp(
  r'^\*\*\* (?:Begin Patch|(?:Update|Add|Delete) File:)',
  multiLine: true,
);

AcpDiff? _singleUnifiedDiff(String section) {
  if (!RegExp(r'^@@\s', multiLine: true).hasMatch(section)) return null;
  String? path;
  // `diff -u` writes a tab and a time stamp after the path.
  final newFile = RegExp(
    r'^\+\+\+\s+(?:b/)?([^\t\r\n]+)',
    multiLine: true,
  ).firstMatch(section)?.group(1)?.trim();
  if (newFile != null && newFile != '/dev/null') path = newFile;
  path ??= RegExp(
    r'^---\s+(?:a/)?([^\t\r\n]+)',
    multiLine: true,
  ).firstMatch(section)?.group(1)?.trim();
  if (path == '/dev/null') path = null;
  path ??= RegExp(
    r'^diff --git\s+a/(.+?)\s+b/',
    multiLine: true,
  ).firstMatch(section)?.group(1)?.trim();
  return AcpDiff(path: path ?? 'changes', unifiedDiff: section);
}

List<AcpDiff> _parseCodexPatch(String text) {
  if (!text.contains('*** Update File:') &&
      !text.contains('*** Add File:') &&
      !text.contains('*** Delete File:')) {
    return const <AcpDiff>[];
  }
  final lines = text.split('\n');
  final diffs = <AcpDiff>[];
  String? currentPath;
  var currentOp = '';
  final body = <String>[];

  void flush() {
    final path = currentPath;
    if (path == null || path.isEmpty) return;
    final buffer = StringBuffer();
    if (currentOp == 'add') {
      buffer
        ..writeln('--- /dev/null')
        ..writeln('+++ b/$path');
      final added = <String>[
        for (final line in body)
          if (line.startsWith('+')) line else '+$line',
      ];
      if (added.isNotEmpty) {
        buffer.writeln('@@ -0,0 +1,${added.length} @@');
        for (final line in added) {
          buffer.writeln(line);
        }
      }
      diffs.add(
        AcpDiff(
          path: path,
          unifiedDiff: buffer.toString().trimRight(),
          newText: added.map((line) => line.substring(1)).join('\n'),
        ),
      );
    } else if (currentOp == 'delete') {
      buffer
        ..writeln('--- a/$path')
        ..writeln('+++ /dev/null');
      final removed = <String>[
        for (final line in body)
          if (line.startsWith('-')) line else '-$line',
      ];
      if (removed.isNotEmpty) {
        buffer.writeln('@@ -1,${removed.length} +0,0 @@');
        for (final line in removed) {
          buffer.writeln(line);
        }
      }
      diffs.add(
        AcpDiff(
          path: path,
          unifiedDiff: buffer.toString().trimRight(),
          oldText: removed.map((line) => line.substring(1)).join('\n'),
        ),
      );
    } else {
      buffer
        ..writeln('--- a/$path')
        ..writeln('+++ b/$path');
      var hasHunkHeader = false;
      for (final line in body) {
        if (line.startsWith('@@')) {
          hasHunkHeader = true;
          buffer.writeln(line == '@@' ? '@@ -1 +1 @@' : line);
        } else {
          if (!hasHunkHeader &&
              (line.startsWith('+') ||
                  line.startsWith('-') ||
                  line.startsWith(' '))) {
            hasHunkHeader = true;
            buffer.writeln('@@ -1 +1 @@');
          }
          buffer.writeln(line);
        }
      }
      if (hasHunkHeader) {
        diffs.add(
          AcpDiff(path: path, unifiedDiff: buffer.toString().trimRight()),
        );
      }
    }
    currentPath = null;
    currentOp = '';
    body.clear();
  }

  for (final line in lines) {
    if (line.startsWith('*** Begin Patch') ||
        line.startsWith('*** End Patch') ||
        line.startsWith('*** End of File')) {
      if (line.startsWith('*** End Patch')) flush();
      continue;
    }
    if (line.startsWith('*** Update File:')) {
      flush();
      currentOp = 'update';
      currentPath = line.substring('*** Update File:'.length).trim();
      continue;
    }
    if (line.startsWith('*** Add File:')) {
      flush();
      currentOp = 'add';
      currentPath = line.substring('*** Add File:'.length).trim();
      continue;
    }
    if (line.startsWith('*** Delete File:')) {
      flush();
      currentOp = 'delete';
      currentPath = line.substring('*** Delete File:'.length).trim();
      continue;
    }
    if (line.startsWith('*** Move to:')) {
      final moved = line.substring('*** Move to:'.length).trim();
      if (moved.isNotEmpty) currentPath = moved;
      continue;
    }
    if (currentPath != null) {
      body.add(line);
    }
  }
  flush();
  return diffs;
}

/// Synthesizes [AcpDiff] items from structured edit/write `rawInput` payloads
/// when the adapter did not emit explicit `AcpToolDiff` blocks.
List<AcpDiff> synthesizeAcpDiffsFromRawInput({
  required Object? rawInput,
  required Map<String, Object?>? inputMap,
  required AcpToolKind kind,
  required String? toolName,
  required List<AcpToolLocation> locations,
  required String Function({
    required String path,
    required String newText,
    String? oldText,
  })
  buildUnifiedDiff,
}) {
  if (inputMap == null || inputMap.isEmpty) return const <AcpDiff>[];
  final locationPath = locations.firstOrNull?.path;
  if (rawInput is Map) {
    final cached = _expandoSynthesizedDiffs[rawInput];
    if (cached != null &&
        cached.locationPath == locationPath &&
        cached.kind == kind &&
        cached.toolName == toolName) {
      return cached.diffs;
    }
  }

  final result = _computeSynthesizedDiffs(
    inputMap: inputMap,
    kind: kind,
    toolName: toolName,
    locations: locations,
    buildUnifiedDiff: buildUnifiedDiff,
  );
  if (rawInput is Map) {
    _expandoSynthesizedDiffs[rawInput] = (
      diffs: result,
      locationPath: locationPath,
      kind: kind,
      toolName: toolName,
    );
  }
  return result;
}

/// The patch source used for tool input, before normalization for display.
String? acpRawInputPatch(Map<String, Object?>? input) =>
    _firstString(input, const ['patch', 'diff', 'input']);

List<AcpDiff> _computeSynthesizedDiffs({
  required Map<String, Object?> inputMap,
  required AcpToolKind kind,
  required String? toolName,
  required List<AcpToolLocation> locations,
  required String Function({
    required String path,
    required String newText,
    String? oldText,
  })
  buildUnifiedDiff,
}) {
  // 1. Patch / diff string in rawInput (e.g. Codex `apply_patch`).
  final patchText = acpRawInputPatch(inputMap);
  if (patchText != null) {
    final parsed = extractAcpDiffsFromText(patchText);
    if (parsed.isNotEmpty) return List<AcpDiff>.unmodifiable(parsed);
  }

  final filePath =
      _firstString(inputMap, const [
        'file_path',
        'filePath',
        'path',
        'abs_path',
        'notebook_path',
        'target_file',
        'filename',
      ]) ??
      locations.firstOrNull?.path;

  // 2. Single-hunk old/new replacement pairs.
  final oldText = _firstStringAllowEmpty(inputMap, const [
    'old_string',
    'old_str',
    'oldText',
    'old_text',
  ]);
  final newText = _firstStringAllowEmpty(inputMap, const [
    'new_string',
    'new_str',
    'newText',
    'new_text',
  ]);
  if (oldText != null || newText != null) {
    final path = filePath ?? 'changes';
    final effectiveNew = newText ?? '';
    return List<AcpDiff>.unmodifiable(<AcpDiff>[
      AcpDiff.lazy(
        path: path,
        computeUnifiedDiff: () => buildUnifiedDiff(
          path: path,
          oldText: oldText,
          newText: effectiveNew,
        ),
        computeLineCounts: () =>
            countAcpUnifiedDiffLines(oldText: oldText, newText: effectiveNew),
        oldText: oldText,
        newText: effectiveNew,
      ),
    ]);
  }

  // 3. Multi-edit array (`edits: [{old_string, new_string}, ...]`).
  final rawEdits = inputMap['edits'];
  if (rawEdits is List && rawEdits.isNotEmpty) {
    final diffs = <AcpDiff>[];
    for (final item in rawEdits) {
      final editMap = asToolJsonMap(item);
      if (editMap == null) continue;
      final editOld = _firstStringAllowEmpty(editMap, const [
        'old_string',
        'old_str',
        'oldText',
        'old_text',
      ]);
      final editNew = _firstStringAllowEmpty(editMap, const [
        'new_string',
        'new_str',
        'newText',
        'new_text',
      ]);
      if (editOld == null && editNew == null) continue;
      final editPath =
          _firstString(editMap, const ['file_path', 'filePath', 'path']) ??
          filePath ??
          'changes';
      final effectiveNew = editNew ?? '';
      diffs.add(
        AcpDiff.lazy(
          path: editPath,
          computeUnifiedDiff: () => buildUnifiedDiff(
            path: editPath,
            oldText: editOld,
            newText: effectiveNew,
          ),
          computeLineCounts: () =>
              countAcpUnifiedDiffLines(oldText: editOld, newText: effectiveNew),
          oldText: editOld,
          newText: effectiveNew,
        ),
      );
    }
    if (diffs.isNotEmpty) return List<AcpDiff>.unmodifiable(diffs);
  }

  // 4. Whole-file Write / create_file tool (`file_path` + `content`).
  final normalizedName = toolName?.trim().toLowerCase() ?? '';
  final isWriteTool =
      kind == AcpToolKind.edit || _writeToolNames.contains(normalizedName);
  if (isWriteTool && filePath != null) {
    final content = _firstStringAllowEmpty(inputMap, const [
      'content',
      'file_text',
      'text',
    ]);
    if (content != null) {
      return List<AcpDiff>.unmodifiable(<AcpDiff>[
        AcpDiff.lazy(
          path: filePath,
          computeUnifiedDiff: () =>
              buildUnifiedDiff(path: filePath, newText: content),
          computeLineCounts: () => countAcpUnifiedDiffLines(newText: content),
          newText: content,
        ),
      ]);
    }
  }

  return const <AcpDiff>[];
}

/// Counts total added and removed lines across [diffs].
({int added, int removed}) countAcpDiffChanges(List<AcpDiff> diffs) {
  var added = 0;
  var removed = 0;
  for (final diff in diffs) {
    if (diff.isPatchless) continue;
    if (diff.fastLineCounts case final counts?) {
      added += counts.added;
      removed += counts.removed;
      continue;
    }
    final text = diff.unifiedDiff;
    if (text.isEmpty) continue;
    var inHunk = false;
    int? oldLeft;
    int? newLeft;
    for (final line in LineSplitter.split(text)) {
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
          added++;
          if (counted) newLeft = newLeft - 1;
        } else if (line.startsWith('-')) {
          removed++;
          if (counted) oldLeft = oldLeft - 1;
        } else if (counted && !line.startsWith(r'\')) {
          oldLeft = oldLeft - 1;
          newLeft = newLeft - 1;
        }
        continue;
      }
      inHunk = false;
      if (line.startsWith('---') ||
          line.startsWith('+++') ||
          line.startsWith('diff ') ||
          line.startsWith('index ')) {
        continue;
      }
      if (line.startsWith('+')) {
        added++;
      } else if (line.startsWith('-')) {
        removed++;
      }
    }
  }
  return (added: added, removed: removed);
}

/// Builds the typed [AcpToolPresentation] for a mapped tool call.
AcpToolPresentation? buildAcpToolPresentation({
  required d.AcpToolCallEntry entry,
  required AcpToolKind kind,
  required AcpToolStatus status,
  required String? toolName,
  required Map<String, Object?>? inputMap,
  required Object? outputDecoded,
  required Map<String, Object?>? outputMap,
  required List<String> visibleOutputBlocks,
  required String? selectedRawOutput,
  required bool rawOutputIsStructured,
  required List<AcpDiff> diffs,
  required List<AcpToolLocation> locations,
  required List<String> terminalIds,
  required int maxToolTextChars,
  String textBeforeDiffs = '',
  List<AcpDisplayTerminal> displayTerminals = const [],
  Map<String, Object?>? rawOutputMap,
  String? promotedReason,
  String? consumedReasonKey,
  AcpBackgroundCommandFacts? background,
}) {
  final isActive =
      status == AcpToolStatus.pending || status == AcpToolStatus.running;
  final normalizedName = toolName?.trim().toLowerCase() ?? '';
  final commandMetaMap = rawOutputMap ?? outputMap;

  // 1. Batched progress (e.g. Fabric calls/audits/operations).
  final batch = _extractBatchPresentation(
    outputDecoded: outputDecoded,
    visibleOutputBlocks: visibleOutputBlocks,
  );
  if (batch != null) return batch;

  // 2. Shell / command execution tools.
  final isCommand =
      kind == AcpToolKind.execute ||
      terminalIds.isNotEmpty ||
      displayTerminals.isNotEmpty ||
      entry.streamedTerminalId != null ||
      entry.streamedTerminalOutput != null ||
      entry.streamedTerminalExitCode != null ||
      entry.streamedTerminalSignal != null ||
      _commandToolNames.contains(normalizedName) ||
      (kind == AcpToolKind.other &&
          inputMap != null &&
          _extractCommandLine(inputMap) != null);
  if (isCommand) {
    return _buildCommandPresentation(
      entry: entry,
      isActive: isActive,
      inputMap: inputMap,
      outputMap: outputMap,
      rawOutputMap: commandMetaMap,
      visibleOutputBlocks: visibleOutputBlocks,
      selectedRawOutput: selectedRawOutput,
      textBeforeDiffs: textBeforeDiffs,
      terminalIds: terminalIds,
      primaryDisplayTerminal: displayTerminals.firstOrNull,
      maxToolTextChars: maxToolTextChars,
      background: background,
    );
  }

  // 3. Edit / write / delete / move tools with diffs (or edit kind).
  if (diffs.isNotEmpty ||
      kind == AcpToolKind.edit ||
      kind == AcpToolKind.delete ||
      kind == AcpToolKind.move) {
    final counts = countAcpDiffChanges(diffs);
    final filePath =
        diffs.firstOrNull?.path ??
        _firstString(inputMap, const [
          'file_path',
          'filePath',
          'path',
          'abs_path',
          'notebook_path',
        ]) ??
        locations.firstOrNull?.path;
    final isNewFile =
        diffs.isNotEmpty &&
        diffs.every(
          (diff) => diff.changes.isNotEmpty
              ? diff.changes.every((change) => change.operation == 'add')
              : diff.oldText == null &&
                    (diff.newText != null ||
                        diff.unifiedDiff.contains('--- /dev/null')),
        );
    return AcpEditToolPresentation(
      diffs: diffs,
      textBeforeDiffs: textBeforeDiffs,
      addedLines: counts.added,
      removedLines: counts.removed,
      isNewFile: isNewFile,
      filePath: filePath,
    );
  }

  // 4. File read / view tools.
  if (kind == AcpToolKind.read ||
      _readToolNames.contains(normalizedName) ||
      isExplicitAcpImageViewTitle(entry.title)) {
    return _buildReadPresentation(
      inputMap: inputMap,
      outputMap: outputMap,
      rawOutputMap: rawOutputMap,
      visibleOutputBlocks: visibleOutputBlocks,
      selectedRawOutput: selectedRawOutput,
      locations: locations,
      maxToolTextChars: maxToolTextChars,
    );
  }

  // 5. Search / grep / glob tools.
  if (kind == AcpToolKind.search || _searchToolNames.contains(normalizedName)) {
    return _buildSearchPresentation(
      status: status,
      toolName: normalizedName,
      inputMap: inputMap,
      outputMap: outputMap,
      visibleOutputBlocks: visibleOutputBlocks,
      selectedRawOutput: selectedRawOutput,
      maxToolTextChars: maxToolTextChars,
    );
  }

  // 6. Web fetch / search tools.
  if (kind == AcpToolKind.fetch || _fetchToolNames.contains(normalizedName)) {
    return _buildFetchPresentation(
      inputMap: inputMap,
      outputMap: outputMap,
      visibleOutputBlocks: visibleOutputBlocks,
      selectedRawOutput: selectedRawOutput,
      maxToolTextChars: maxToolTextChars,
    );
  }

  // 7. Generic / MCP / subagent / other structured tool.
  final inputs = _extractToolFields(
    inputMap,
    consumedReasonKey: consumedReasonKey,
    promotedReason: promotedReason,
  );
  final outputFields = _extractToolFields(outputMap, excludeTruncated: true);
  final outputText = selectedRawOutput;
  if (inputs.isEmpty &&
      outputFields.isEmpty &&
      (outputText == null || outputText.isEmpty)) {
    return null;
  }
  return AcpStructuredToolPresentation(
    inputs: inputs,
    outputText: outputText,
    outputIsMarkdown:
        outputText != null &&
        !rawOutputIsStructured &&
        looksLikeMarkdownToolOutput(outputText),
    outputIsJson: rawOutputIsStructured,
    outputFields: outputFields,
  );
}

AcpCommandToolPresentation _buildCommandPresentation({
  required d.AcpToolCallEntry entry,
  required bool isActive,
  required Map<String, Object?>? inputMap,
  required Map<String, Object?>? outputMap,
  required Map<String, Object?>? rawOutputMap,
  required List<String> visibleOutputBlocks,
  required String? selectedRawOutput,
  required String textBeforeDiffs,
  required List<String> terminalIds,
  required int maxToolTextChars,
  AcpDisplayTerminal? primaryDisplayTerminal,
  AcpBackgroundCommandFacts? background,
}) {
  final metaResponse = asToolJsonMap(acpMetaToolResponseRaw(entry.meta));

  final command =
      _extractCommandLine(inputMap) ?? primaryDisplayTerminal?.command;
  final cwd =
      primaryDisplayTerminal?.cwd ??
      entry.streamedTerminalCwd ??
      _firstString(inputMap, const [
        'cwd',
        'workdir',
        'working_directory',
        'workingDirectory',
      ]);
  final description = _firstString(inputMap, const [
    'description',
    'explanation',
    'justification',
    'reason',
  ]);
  final terminalId =
      primaryDisplayTerminal?.terminalId ??
      terminalIds.firstOrNull ??
      entry.streamedTerminalId;
  final streamedOutput =
      primaryDisplayTerminal != null && primaryDisplayTerminal.output.isNotEmpty
      ? primaryDisplayTerminal.output
      : entry.streamedTerminalOutput;

  final explicitStdout =
      _firstStringAllowEmpty(outputMap, const ['stdout', 'output']) ??
      (visibleOutputBlocks.isEmpty
          ? _firstStringAllowEmpty(rawOutputMap, const ['stdout', 'output']) ??
                _firstStringAllowEmpty(metaResponse, const ['stdout'])
          : null);
  final explicitStderr =
      _firstStringAllowEmpty(outputMap, const ['stderr']) ??
      _firstStringAllowEmpty(rawOutputMap, const ['stderr']) ??
      _firstStringAllowEmpty(metaResponse, const ['stderr']);

  final contentText = visibleOutputBlocks.isEmpty
      ? null
      : _boundText(visibleOutputBlocks.join('\n\n'), maxToolTextChars);

  // Extracting diffs removes their leading text from the content blocks.
  // A command can also report separate stdout, such as a completion message.
  final preamble = textBeforeDiffs.isEmpty
      ? ''
      : AcpCommandToolPresentation.normalizeForComparison(textBeforeDiffs);
  bool containsPreamble(String? text) =>
      text != null &&
      AcpCommandToolPresentation.normalizeForComparison(text)
          .contains(preamble);

  final showTextBeforeDiffs =
      preamble.isNotEmpty &&
      !containsPreamble(explicitStderr) &&
      !containsPreamble(streamedOutput);
  final String? stdout;
  if (explicitStdout != null && explicitStdout.isNotEmpty) {
    final output = _boundText(explicitStdout, maxToolTextChars);
    stdout = showTextBeforeDiffs && !containsPreamble(output)
        ? _boundText('$textBeforeDiffs\n$output', maxToolTextChars)
        : output;
  } else if (contentText != null &&
      contentText.isNotEmpty &&
      contentText.trim() != streamedOutput?.trim()) {
    stdout = contentText;
  } else if (explicitStderr == null &&
      outputMap == null &&
      rawOutputMap == null &&
      selectedRawOutput != null &&
      selectedRawOutput.isNotEmpty &&
      selectedRawOutput.trim() != streamedOutput?.trim()) {
    stdout = _boundText(selectedRawOutput, maxToolTextChars);
  } else if (showTextBeforeDiffs) {
    stdout = textBeforeDiffs;
  } else {
    stdout = null;
  }

  final stderr = explicitStderr != null && explicitStderr.isNotEmpty
      ? _boundText(explicitStderr, maxToolTextChars)
      : null;

  final exitCode =
      primaryDisplayTerminal?.exitCode ??
      entry.streamedTerminalExitCode ??
      _firstInt(outputMap, const [
        'exitCode',
        'exit_code',
        'returncode',
        'exitStatus',
        'code',
      ]) ??
      _firstInt(rawOutputMap, const [
        'exitCode',
        'exit_code',
        'returncode',
        'exitStatus',
        'code',
      ]) ??
      _firstInt(metaResponse, const ['exitCode', 'exit_code', 'returncode']);
  final signal =
      primaryDisplayTerminal?.signal ??
      entry.streamedTerminalSignal ??
      _firstString(outputMap, const ['signal']) ??
      _firstString(rawOutputMap, const ['signal']) ??
      _firstString(metaResponse, const ['signal']);
  final exited =
      primaryDisplayTerminal?.exited ?? (exitCode != null || signal != null);
  final interrupted =
      outputMap?['interrupted'] == true ||
      rawOutputMap?['interrupted'] == true ||
      metaResponse?['interrupted'] == true;
  final hasStreamContent =
      terminalIds.isNotEmpty ||
      primaryDisplayTerminal != null ||
      (streamedOutput?.isNotEmpty ?? false) ||
      (contentText?.isNotEmpty ?? false);
  final outputTruncated =
      (primaryDisplayTerminal?.outputTruncated ?? false) ||
      entry.streamedTerminalOutputTruncated ||
      outputMap?['truncated'] == true ||
      outputMap?['_truncated'] == true ||
      rawOutputMap?['truncated'] == true ||
      rawOutputMap?['_truncated'] == true;

  return AcpCommandToolPresentation(
    command: command,
    cwd: cwd,
    description: description,
    terminalId: terminalId,
    streamedOutput: streamedOutput,
    stdout: stdout,
    stderr: stderr,
    exitCode: exitCode,
    signal: signal,
    exited: exited,
    interrupted: interrupted,
    isLiveOutput:
        isActive &&
        !(primaryDisplayTerminal?.exited ?? false) &&
        hasStreamContent,
    outputTruncated: outputTruncated,
    runsInBackground: background != null,
    outputPath: background?.outputPath,
    canCancel: primaryDisplayTerminal?.canCancel ?? false,
  );
}

AcpReadToolPresentation _buildReadPresentation({
  required Map<String, Object?>? inputMap,
  required Map<String, Object?>? outputMap,
  required Map<String, Object?>? rawOutputMap,
  required List<String> visibleOutputBlocks,
  required String? selectedRawOutput,
  required List<AcpToolLocation> locations,
  required int maxToolTextChars,
}) {
  final filePath =
      _firstString(inputMap, const [
        'file_path',
        'filePath',
        'path',
        'Path',
        'image_path',
        'imagePath',
        'abs_path',
        'target_file',
        'filename',
      ]) ??
      locations.firstOrNull?.path;
  var startLine =
      _firstInt(inputMap, const [
        'offset',
        'line',
        'start_line',
        'startLine',
        'from',
      ]) ??
      locations.firstOrNull?.line;
  var endLine = _firstInt(inputMap, const ['end_line', 'endLine', 'to']);
  final limit = _firstInt(inputMap, const ['limit', 'line_count']);

  final rawContent = visibleOutputBlocks.isNotEmpty
      ? visibleOutputBlocks.join('\n')
      : _firstStringAllowEmpty(outputMap, const [
              'content',
              'text',
              'output',
            ]) ??
            (outputMap == null ? selectedRawOutput : null);

  String? content;
  var truncated =
      outputMap?['truncated'] == true ||
      outputMap?['_truncated'] == true ||
      rawOutputMap?['truncated'] == true ||
      rawOutputMap?['_truncated'] == true;
  if (rawContent != null && rawContent.isNotEmpty) {
    final unwrapped = _unwrapNumberedLines(rawContent);
    if (unwrapped != null) {
      startLine ??= unwrapped.startLine;
      endLine ??= unwrapped.endLine;
      content = unwrapped.content;
    } else {
      content = rawContent;
    }
    if (content.length > maxToolTextChars) {
      content = _boundText(content, maxToolTextChars);
      truncated = true;
    }
  }

  final lineCount = content == null || content.isEmpty
      ? null
      : content.split('\n').length;
  final totalLines =
      _firstInt(outputMap, const [
        'totalLines',
        'total_lines',
        'numLines',
        'lineCount',
      ]) ??
      _firstInt(rawOutputMap, const [
        'totalLines',
        'total_lines',
        'numLines',
        'lineCount',
      ]) ??
      lineCount;
  if (endLine == null && startLine != null) {
    if (lineCount != null && lineCount > 0) {
      endLine = startLine + lineCount - 1;
    } else if (limit != null && limit > 0) {
      endLine = startLine + limit - 1;
    }
  }

  return AcpReadToolPresentation(
    filePath: filePath,
    startLine: startLine,
    endLine: endLine,
    totalLines: totalLines,
    language: filePath == null ? null : detectLanguageFromFilename(filePath),
    content: content,
    truncated: truncated,
  );
}

({String content, int startLine, int endLine})? _unwrapNumberedLines(
  String raw,
) {
  final lines = raw.split('\n');
  final stripped = <String>[];
  int? firstNumber;
  var lastNumber = 0;
  var matchedCount = 0;
  for (final line in lines) {
    if (line.isEmpty) {
      stripped.add('');
      continue;
    }
    final match = _numberedLinePattern.firstMatch(line);
    if (match == null) return null;
    final number = int.tryParse(match.group(1)!);
    if (number == null) return null;
    firstNumber ??= number;
    lastNumber = number;
    matchedCount++;
    stripped.add(match.group(2)!);
  }
  if (matchedCount == 0 || firstNumber == null) return null;
  return (
    content: stripped.join('\n'),
    startLine: firstNumber,
    endLine: lastNumber,
  );
}

const _fileListSearchToolNames = <String>{
  'glob',
  'find_files',
  'find_by_name',
  'list_dir',
  'find',
};

final _alphanumericChar = RegExp('[A-Za-z0-9]');
final _digitsOnly = RegExp(r'^\d+$');
final _extensionFilename = RegExp(r'^[A-Za-z0-9._-]+\.[A-Za-z0-9]{1,12}$');
final _bareFilenameToken = RegExp(r'^[A-Za-z0-9._-][A-Za-z0-9._+@~-]*$');

AcpSearchToolPresentation _buildSearchPresentation({
  required AcpToolStatus status,
  required String toolName,
  required Map<String, Object?>? inputMap,
  required Map<String, Object?>? outputMap,
  required List<String> visibleOutputBlocks,
  required String? selectedRawOutput,
  required int maxToolTextChars,
}) {
  final pattern = _firstString(inputMap, const [
    'pattern',
    'query',
    'regex',
    'search',
    'glob',
  ]);
  final scopePath = _firstString(inputMap, const [
    'path',
    'directory',
    'dir',
    'cwd',
    'root',
  ]);
  final glob = _firstString(inputMap, const [
    'glob',
    'include',
    'file_pattern',
    'filePattern',
  ]);
  final mode = _firstString(inputMap, const ['output_mode', 'mode', 'type']);

  final matches = <AcpSearchMatch>[];
  var truncated =
      outputMap?['truncated'] == true || outputMap?['_truncated'] == true;
  var totalCount = _firstInt(outputMap, const [
    'totalMatches',
    'total_matches',
    'count',
    'numFiles',
    'numMatches',
  ]);

  if (outputMap != null) {
    final structuredList =
        outputMap['matches'] ?? outputMap['results'] ?? outputMap['files'];
    if (structuredList is List) {
      totalCount ??= structuredList.length;
      for (final item in structuredList) {
        if (matches.length >= kAcpMaxSearchMatches) {
          truncated = true;
          break;
        }
        final match = _parseStructuredSearchMatch(item);
        if (match != null) matches.add(match);
      }
    }
  }

  if (matches.isEmpty && status != AcpToolStatus.failed) {
    final text = visibleOutputBlocks.isNotEmpty
        ? visibleOutputBlocks.join('\n')
        : _firstString(outputMap, const ['output', 'stdout', 'text']) ??
              (outputMap == null ? selectedRawOutput : null);
    if (text != null && text.isNotEmpty) {
      final isFileListMode =
          _fileListSearchToolNames.contains(toolName) ||
          mode == 'files_with_matches' ||
          mode == 'files';
      final parsed = _parseTextSearchMatches(
        _boundText(text, maxToolTextChars),
        preferFileList: isFileListMode,
      );
      matches.addAll(parsed.matches);
      totalCount ??= parsed.totalCount;
      truncated |= parsed.truncated;
    }
  }

  return AcpSearchToolPresentation(
    pattern: pattern,
    scopePath: scopePath,
    glob: glob == pattern ? null : glob,
    mode: mode,
    matches: matches,
    totalMatchCount: totalCount ?? (matches.isEmpty ? null : matches.length),
    truncated: truncated,
  );
}

AcpSearchMatch? _parseStructuredSearchMatch(Object? item) {
  if (item is String) {
    return _parseSearchMatchLine(item.trim(), allowExtensionlessBare: true);
  }
  final map = asToolJsonMap(item);
  if (map == null) return null;
  final path = _firstString(map, const ['path', 'file', 'filename', 'uri']);
  if (path == null) return null;
  final line = _firstInt(map, const ['line', 'lineNumber', 'line_number']);
  final preview = _firstString(map, const [
    'preview',
    'text',
    'content',
    'line_text',
    'match',
  ]);
  return AcpSearchMatch(path: path, line: line, preview: preview);
}

({List<AcpSearchMatch> matches, int totalCount, bool truncated})
_parseTextSearchMatches(String text, {bool preferFileList = false}) {
  final nonEmptyLines = <String>[
    for (final rawLine in text.split('\n'))
      if (rawLine.trim().isNotEmpty) rawLine.trim(),
  ];
  final allLinesAreFilePaths =
      nonEmptyLines.isNotEmpty && nonEmptyLines.every(_isValidBareFilePath);
  final allowExtensionlessBare = preferFileList || allLinesAreFilePaths;
  final matches = <AcpSearchMatch>[];
  var total = 0;
  var truncated = false;
  for (final trimmed in nonEmptyLines) {
    final parsed = _parseSearchMatchLine(
      trimmed,
      allowExtensionlessBare: allowExtensionlessBare,
    );
    if (parsed == null) continue;
    total++;
    if (matches.length < kAcpMaxSearchMatches) {
      matches.add(parsed);
    } else {
      truncated = true;
    }
  }
  return (matches: matches, totalCount: total, truncated: truncated);
}

AcpSearchMatch? _parseSearchMatchLine(
  String line, {
  bool allowExtensionlessBare = false,
}) {
  if (line.isEmpty) return null;
  final full = _grepMatchPattern.firstMatch(line);
  if (full != null) {
    final path = full.group(1)!.trim();
    final lineNumber = int.tryParse(full.group(2)!);
    final preview = full.group(3)!.trim();
    if (_isValidGrepPath(path)) {
      return AcpSearchMatch(
        path: path,
        line: lineNumber,
        preview: preview.isEmpty ? null : preview,
      );
    }
  }
  final pathLine = _grepPathLinePattern.firstMatch(line);
  if (pathLine != null) {
    final path = pathLine.group(1)!.trim();
    final lineNumber = int.tryParse(pathLine.group(2)!);
    if (_isValidGrepPath(path)) {
      return AcpSearchMatch(path: path, line: lineNumber);
    }
  }
  if (!line.contains(' ') &&
      (allowExtensionlessBare
          ? _isValidBareFilePath(line)
          : _looksLikeQualifiedFilePath(line))) {
    return AcpSearchMatch(path: line);
  }
  return null;
}

bool _hasValidPathBaseline(String value) {
  if (value.isEmpty || value.length > 512) return false;
  if (value == '.' || value == '..') return false;
  if (value.startsWith('http://') || value.startsWith('https://')) return false;
  if (_digitsOnly.hasMatch(value)) return false;
  if (!_alphanumericChar.hasMatch(value)) return false;
  for (var i = 0; i < value.length; i++) {
    final code = value.codeUnitAt(i);
    if (code < 0x20 || code == 0x7F) return false;
  }
  return true;
}

bool _isValidGrepPath(String value) {
  if (!_hasValidPathBaseline(value)) return false;
  if (value.contains('/') || value.contains(r'\')) return true;
  return _bareFilenameToken.hasMatch(value);
}

bool _looksLikeQualifiedFilePath(String value) {
  if (!_hasValidPathBaseline(value)) return false;
  return value.contains('/') ||
      value.contains(r'\') ||
      _extensionFilename.hasMatch(value);
}

bool _isValidBareFilePath(String value) {
  if (!_hasValidPathBaseline(value) || value.contains(' ')) return false;
  if (value.contains('/') || value.contains(r'\')) return true;
  return _bareFilenameToken.hasMatch(value);
}

AcpFetchToolPresentation _buildFetchPresentation({
  required Map<String, Object?>? inputMap,
  required Map<String, Object?>? outputMap,
  required List<String> visibleOutputBlocks,
  required String? selectedRawOutput,
  required int maxToolTextChars,
}) {
  final url = _firstString(inputMap, const ['url', 'uri']);
  final uri = url == null ? null : Uri.tryParse(url);
  final host = (uri?.host.isNotEmpty ?? false) ? uri!.host : null;
  final query = _firstString(inputMap, const ['query', 'q']);
  final prompt = _firstString(inputMap, const ['prompt']);
  final rawContent = visibleOutputBlocks.isNotEmpty
      ? visibleOutputBlocks.join('\n\n')
      : _firstString(outputMap, const [
              'content',
              'markdown',
              'result',
              'text',
              'body',
            ]) ??
            (outputMap == null ? selectedRawOutput : null);
  final content = rawContent == null
      ? null
      : _boundText(rawContent, maxToolTextChars);
  return AcpFetchToolPresentation(
    url: url,
    host: host,
    query: query,
    prompt: prompt,
    content: content,
    isMarkdown: content != null && looksLikeMarkdownToolOutput(content),
  );
}

AcpBatchToolPresentation? _extractBatchPresentation({
  required Object? outputDecoded,
  required List<String> visibleOutputBlocks,
}) {
  var candidate = outputDecoded;
  var items = _parseBatchPayload(candidate);
  if (items == null) {
    for (final block in visibleOutputBlocks) {
      final decoded = decodeJsonToolPayload(block);
      items = _parseBatchPayload(decoded);
      if (items != null) {
        candidate = decoded;
        break;
      }
    }
  }
  if (items == null || items.isEmpty) return null;
  final map = candidate is Map ? candidate : null;
  final summary = map == null
      ? null
      : _firstString(asToolJsonMap(map), const ['message', 'summary']);
  final error = map == null
      ? null
      : _firstString(asToolJsonMap(map), const ['error']);
  return AcpBatchToolPresentation(items: items, summary: summary, error: error);
}

List<AcpBatchToolItem>? _parseBatchPayload(Object? payload) {
  List<Object?>? calls;
  if (payload is Map) {
    for (final key in const ['calls', 'audits', 'operations']) {
      final candidate = payload[key];
      if (candidate is List) {
        final values = candidate
            .cast<Object?>()
            .take(kAcpMaxBatchItems)
            .toList(growable: false);
        if (values.any(_looksLikeBatchCall)) {
          calls = values;
          break;
        }
      }
    }
  } else if (payload is List) {
    final values = payload
        .cast<Object?>()
        .take(kAcpMaxBatchItems)
        .toList(growable: false);
    if (values.any(_looksLikeBatchCall)) {
      calls = values;
    }
  }
  if (calls == null) return null;
  final items = <AcpBatchToolItem>[];
  for (final value in calls) {
    if (value is! Map || !_looksLikeBatchCall(value)) continue;
    final map = asToolJsonMap(value);
    if (map == null) continue;
    final tool =
        _firstString(map, const [
          'toolName',
          'label',
          'action',
          'tool',
          'ref',
        ]) ??
        'tool';
    final statusRaw =
        _firstString(map, const ['status', 'outcome']) ??
        (map['success'] is bool
            ? (map['success'] == true ? 'completed' : 'failed')
            : null);
    final argsMap = asToolJsonMap(map['args']);
    final subject =
        _subjectFromInput(argsMap, allowDescriptionFallback: true) ??
        _compactBatchArgs(map['args']);
    final detail = _extractBatchDetail(map);
    items.add(
      AcpBatchToolItem(
        tool: tool,
        status: _parseBatchStatus(statusRaw),
        subject: subject,
        detail: detail,
      ),
    );
  }
  return items.isEmpty ? null : items;
}

bool _looksLikeBatchCall(Object? value) {
  if (value is! Map) return false;
  return value.containsKey('toolName') ||
      (value.containsKey('label') && value.containsKey('args')) ||
      (value.containsKey('action') && value.containsKey('outcome')) ||
      (value.containsKey('tool') &&
          (value.containsKey('result') ||
              value.containsKey('status') ||
              value.containsKey('args') ||
              value.containsKey('error')));
}

AcpToolStatus _parseBatchStatus(String? status) => switch (status
    ?.trim()
    .toLowerCase()) {
  'completed' ||
  'complete' ||
  'ok' ||
  'success' ||
  'succeeded' => AcpToolStatus.completed,
  'in_progress' || 'running' || 'active' || 'started' => AcpToolStatus.running,
  'paused' => AcpToolStatus.paused,
  'failed' || 'error' || 'errored' => AcpToolStatus.failed,
  'cancelled' || 'canceled' || 'aborted' => AcpToolStatus.cancelled,
  _ => AcpToolStatus.pending,
};

String? _compactBatchArgs(Object? args) {
  if (args == null) return null;
  if (args is String) return _normalizeSubject(args);
  if (args is Map && args.isNotEmpty) {
    final parts = <String>[];
    for (final entry in args.entries.take(3)) {
      final value = entry.value;
      if (value == null) continue;
      final text = value is String ? value : value.toString();
      if (text.trim().isEmpty) continue;
      parts.add('${entry.key}: ${text.trim()}');
    }
    return parts.isEmpty ? null : _normalizeSubject(parts.join(', '));
  }
  return null;
}

String? _extractBatchDetail(Map<String, Object?> call) {
  String? textFromContent(Object? content) {
    if (content is! Iterable) return null;
    final texts = <String>[];
    for (final block in content.take(32)) {
      if (block is Map && block['type'] == 'text' && block['text'] is String) {
        final text = (block['text'] as String).trim();
        if (text.isNotEmpty) texts.add(text);
      }
    }
    return texts.isEmpty ? null : _normalizeSubject(texts.join(' '));
  }

  final direct = textFromContent(call['content']);
  if (direct != null) return direct;
  final result = call['result'];
  if (result is Map) {
    final resultMap = asToolJsonMap(result);
    final nested = textFromContent(resultMap?['content']);
    if (nested != null) return nested;
    final message = _firstString(resultMap, const [
      'output',
      'stdout',
      'stderr',
      'message',
      'error',
    ]);
    if (message != null) return _normalizeSubject(message);
  }
  if (result is String && result.trim().isNotEmpty) {
    return _normalizeSubject(result);
  }
  final directMessage = _firstString(call, const [
    'error',
    'message',
    'detail',
  ]);
  if (directMessage != null) return _normalizeSubject(directMessage);
  return null;
}

List<AcpToolField> _extractToolFields(
  Map<String, Object?>? map, {
  bool excludeTruncated = false,
  String? consumedReasonKey,
  String? promotedReason,
}) {
  if (map == null || map.isEmpty) return const <AcpToolField>[];
  final normalizedPromotedReason = promotedReason?.trim().toLowerCase();
  final fields = <AcpToolField>[];
  for (final entry in map.entries) {
    if (fields.length >= kAcpMaxStructuredFields) break;
    if (excludeTruncated && entry.key == '_truncated') continue;
    if (consumedReasonKey != null && entry.key == consumedReasonKey) continue;
    final value = entry.value;
    if (value == null) continue;
    final lowerKey = entry.key.toLowerCase();
    if (normalizedPromotedReason != null &&
        _allReasonKeyLowerSet.contains(lowerKey) &&
        value is String) {
      final normalizedValue = _normalizeReason(value)?.toLowerCase();
      if (normalizedValue == normalizedPromotedReason) continue;
    }
    final formatted = _formatFieldValue(value);
    if (formatted.isEmpty) continue;
    final isPath =
        _pathKeys.contains(lowerKey) ||
        (!formatted.contains('\n') &&
            !formatted.contains(' ') &&
            (formatted.startsWith('/') || formatted.startsWith('file://')));
    fields.add(
      AcpToolField(
        key: entry.key,
        value: formatted,
        isPath: isPath,
        isMultiline: formatted.contains('\n'),
      ),
    );
  }
  return fields;
}

String _formatFieldValue(Object value) {
  if (value is String) return _boundText(value, kAcpMaxFieldValueChars);
  if (value is num || value is bool) return value.toString();
  if (value is List &&
      value.every((item) => item is String || item is num || item is bool)) {
    return _boundText(value.join(', '), kAcpMaxFieldValueChars);
  }
  try {
    return _boundText(
      const JsonEncoder.withIndent('  ').convert(value),
      kAcpMaxFieldValueChars,
    );
  } on Object {
    return _boundText(value.toString(), kAcpMaxFieldValueChars);
  }
}

/// Whether [value] contains Markdown constructs suitable for rich rendering.
bool looksLikeMarkdownToolOutput(String value) {
  const probeChars = 8192;
  final text = value.length > probeChars
      ? value.substring(0, probeChars).trimLeft()
      : value.trimLeft();
  return _markdownFenceLine.hasMatch(text) ||
      _markdownHeadingLine.hasMatch(text) ||
      _markdownQuoteLine.hasMatch(text) ||
      _markdownListLine.hasMatch(text) ||
      _markdownInlineLink.hasMatch(text) ||
      _markdownInlineCode.hasMatch(text) ||
      text.contains('**') ||
      _markdownTableLine.hasMatch(text);
}

String? _extractCommandLine(Map<String, Object?>? inputMap) {
  if (inputMap == null) return null;
  final raw = inputMap['command'] ?? inputMap['cmd'] ?? inputMap['script'];
  if (raw is String && raw.trim().isNotEmpty) {
    final args = inputMap['args'];
    if (args is List && args.isNotEmpty && args.every(_isScalar)) {
      return '${raw.trim()} ${args.join(' ')}';
    }
    return raw.trim();
  }
  if (raw is List && raw.isNotEmpty && raw.every(_isScalar)) {
    return raw.join(' ').trim();
  }
  return null;
}

String? _firstString(Map<String, Object?>? map, List<String> keys) {
  if (map == null) return null;
  for (final key in keys) {
    final value = map[key];
    if (value is String && value.trim().isNotEmpty) return value.trim();
  }
  return null;
}

String? _firstStringAllowEmpty(Map<String, Object?>? map, List<String> keys) {
  if (map == null) return null;
  for (final key in keys) {
    final value = map[key];
    if (value is String) return value;
  }
  return null;
}

int? _firstInt(Map<String, Object?>? map, List<String> keys) {
  if (map == null) return null;
  for (final key in keys) {
    final value = map[key];
    if (value is int) return value;
    if (value is num && value == value.toInt()) return value.toInt();
    if (value is String) {
      final parsed = int.tryParse(value.trim());
      if (parsed != null) return parsed;
    }
  }
  return null;
}

String _boundText(String value, int maxChars) {
  if (value.length <= maxChars) return value;
  final keep = math.max(0, maxChars - 1);
  return '${value.substring(0, keep)}…';
}
