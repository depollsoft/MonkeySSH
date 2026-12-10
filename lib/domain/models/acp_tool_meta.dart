import 'dart:convert';

import 'acp_json.dart';

/// Maximum UTF-8 byte length accepted for a parent tool-call/use identifier in
/// ACP `_meta`, kept in parity with MonkeyMux (`acp_bridge_background.go`).
const acpMaxParentToolCallIdBytes = 256;

/// Reserved ACP protocol `_meta` keys that hold transport/UI payloads rather
/// than provider-specific metadata namespaces.
const acpProtocolToolMetaKeys = <String>{
  'ui',
  'terminal_info',
  'terminal_exit',
  'terminal_output',
  'terminal_output_delta',
};

/// Structural keys preserved when compacting an oversized provider `_meta`
/// namespace.
const acpCompactedProviderMetaKeys = <String>[
  'toolName',
  'tool_name',
  'parentToolCallId',
  'parentToolUseId',
  'parent_tool_call_id',
  'parent_tool_use_id',
  'subagent',
  'model',
  'modelId',
  'model_id',
  'modelName',
  'model_name',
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

const _parentToolIdKeys = <String>[
  'parentToolCallId',
  'parentToolUseId',
  'parent_tool_call_id',
  'parent_tool_use_id',
];

const _toolNameKeys = <String>['toolName', 'tool_name'];

const _toolResponseKeys = <String>['toolResponse', 'tool_response'];

/// Iterates every non-empty nested provider-namespace object in [meta] in
/// deterministic sorted-key order, skipping ACP protocol-reserved maps
/// ([acpProtocolToolMetaKeys]).
Iterable<MapEntry<String, AcpJsonMap>> acpProviderToolMetaNamespaces(
  AcpJsonMap meta,
) sync* {
  final keys = meta.keys.toList(growable: false)..sort();
  for (final key in keys) {
    if (acpProtocolToolMetaKeys.contains(key)) continue;
    final nested = AcpJson.object(meta[key]);
    if (nested != null && nested.isNotEmpty) {
      yield MapEntry(key, nested);
    }
  }
}

/// Extracts the machine-readable tool name from [meta], checking top-level
/// standard keys first and then any nested provider namespace.
String? acpMetaToolName(AcpJsonMap meta) {
  final direct = _firstNonBlankString(meta, _toolNameKeys);
  if (direct != null) return direct;
  for (final MapEntry(value: nested) in acpProviderToolMetaNamespaces(meta)) {
    final name = _firstNonBlankString(nested, _toolNameKeys);
    if (name != null) return name;
  }
  return null;
}

/// Extracts a parent tool-call identifier from [meta], checking top-level
/// standard keys first and then any nested provider namespace.
String? acpMetaParentToolCallId(AcpJsonMap meta) {
  final direct = _firstIdentifier(meta, _parentToolIdKeys);
  if (direct != null) return direct;
  for (final MapEntry(value: nested) in acpProviderToolMetaNamespaces(meta)) {
    final parentId = _firstIdentifier(nested, _parentToolIdKeys);
    if (parentId != null) return parentId;
  }
  return null;
}

/// Returns whether [meta] marks a tool call as a subagent, checking top-level
/// `subagent` first and then any nested provider namespace.
bool acpMetaIsSubagent(AcpJsonMap meta) {
  if (meta['subagent'] == true) return true;
  for (final MapEntry(value: nested) in acpProviderToolMetaNamespaces(meta)) {
    if (nested['subagent'] == true) return true;
  }
  return false;
}

/// Returns whether [meta] marks an update as belonging to a subagent turn —
/// either via an explicit boolean `subagent: true` flag or a valid bounded
/// parent tool-call/use ID string — matching MonkeyMux's prompt-echo rule.
bool acpMetaIsSubagentTurn(AcpJsonMap meta) =>
    acpMetaIsSubagent(meta) || acpMetaParentToolCallId(meta) != null;

/// Extracts the raw structured tool-response value from [meta], checking
/// top-level keys first and then any nested provider namespace.
Object? acpMetaToolResponseRaw(AcpJsonMap meta) {
  final direct = _firstPresent(meta, _toolResponseKeys);
  if (direct != null) return direct;
  for (final MapEntry(value: nested) in acpProviderToolMetaNamespaces(meta)) {
    final response = _firstPresent(nested, _toolResponseKeys);
    if (response != null) return response;
  }
  return null;
}

/// Extracts a JSON-object tool response from [meta], or `null` when absent or
/// not an object.
AcpJsonMap? acpMetaToolResponse(AcpJsonMap meta) =>
    AcpJson.object(acpMetaToolResponseRaw(meta));

/// Returns whether [meta] carries a model-cycle origin marker (top-level
/// `origin`, a vendor-prefixed `.../origin` map such as `_claude/origin`, or
/// a nested namespace `origin` map).
bool acpMetaHasOrigin(AcpJsonMap meta) {
  if (meta['origin'] is Map) return true;
  for (final entry in meta.entries) {
    if (entry.key.endsWith('/origin') && entry.value is Map) return true;
  }
  for (final MapEntry(value: nested) in acpProviderToolMetaNamespaces(meta)) {
    if (nested['origin'] is Map) return true;
  }
  return false;
}

/// Compacts an oversized provider namespace map down to its small structural
/// keys so parent links, tool names, and reasons survive truncation.
AcpJsonMap compactAcpProviderMetaNamespace(AcpJsonMap namespace) {
  final compacted = <String, Object?>{};
  for (final key in acpCompactedProviderMetaKeys) {
    final value = namespace[key];
    if (value == null) continue;
    if (value is String || value is bool || value is num) {
      compacted[key] = value;
    }
  }
  return compacted;
}

String? _firstNonBlankString(AcpJsonMap map, List<String> keys) {
  for (final key in keys) {
    final value = AcpJson.string(map, key)?.trim();
    if (value != null && value.isNotEmpty) return value;
  }
  return null;
}

String? _firstIdentifier(AcpJsonMap map, List<String> keys) {
  for (final key in keys) {
    final value = map[key];
    if (value is! String) continue;
    final trimmed = value.trim();
    if (trimmed.isEmpty ||
        trimmed.length > acpMaxParentToolCallIdBytes ||
        utf8.encode(trimmed).length > acpMaxParentToolCallIdBytes) {
      continue;
    }
    return trimmed;
  }
  return null;
}

Object? _firstPresent(AcpJsonMap map, List<String> keys) {
  for (final key in keys) {
    final value = map[key];
    if (value != null) return value;
  }
  return null;
}
