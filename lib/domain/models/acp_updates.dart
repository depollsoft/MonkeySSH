import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';

import 'acp_content.dart';
import 'acp_json.dart';
import 'acp_protocol.dart';

/// An unknown or provider-extension JSON-RPC notification received from an
/// ACP agent (for example `github.com/copilot/sessionEvent`,
/// `_session/retrying`, or `mcp/message`).
final class AcpExtensionNotification {
  /// Creates an extension notification.
  const AcpExtensionNotification({
    required this.method,
    required this.params,
    required this.raw,
    this.isReplay = false,
  });

  /// JSON-RPC notification method.
  final String method;

  /// Raw notification parameters.
  final Object? params;

  /// Complete notification frame.
  final AcpJsonMap raw;

  /// Whether this notification was replayed from transport history.
  final bool isReplay;
}

/// A streamed ACP update associated with a session.
sealed class AcpSessionUpdate implements AcpExtensible {
  const AcpSessionUpdate();

  /// Parses a known or extension session update.
  factory AcpSessionUpdate.fromJson(AcpJsonMap json) => switch (AcpJson.string(
    json,
    'sessionUpdate',
  )) {
    'user_message_chunk' => AcpContentChunkUpdate.fromJson(json),
    'agent_message_chunk' => AcpContentChunkUpdate.fromJson(json),
    'agent_thought_chunk' => AcpContentChunkUpdate.fromJson(json),
    'user_message' ||
    'agent_message' ||
    'agent_thought' => AcpMessageUpdate.fromJson(json),
    'tool_call' => AcpToolCallUpdate.fromJson(json, isInitial: true),
    'tool_call_update' => AcpToolCallUpdate.fromJson(json),
    'tool_call_content_chunk' => AcpToolCallContentChunkUpdate.fromJson(json),
    'terminal_update' => AcpTerminalUpdate.fromJson(json),
    'terminal_output_chunk' => AcpTerminalOutputChunkUpdate.fromJson(json),
    'state_update' => AcpStateUpdate.fromJson(json),
    'replay_complete' => AcpReplayCompleteUpdate.fromJson(json),
    'notice' => AcpNoticeUpdate.fromJson(json),
    'compaction_update' ||
    'compaction_summary_chunk' ||
    'subagent_update' ||
    'session_message' ||
    'session_message_chunk' ||
    'plan_update' ||
    'plan_removed' => AcpActivityUpdate(json),
    'plan' => AcpPlanUpdate.fromJson(json),
    'prompt_suggestions_update' => AcpPromptSuggestionsUpdate.fromJson(json),
    'cursor_update' => AcpCursorUpdate.fromJson(json),
    'session_rewound' => AcpSessionRewoundUpdate.fromJson(json),
    'available_commands_update' => AcpAvailableCommandsUpdate.fromJson(json),
    'current_mode_update' => AcpCurrentModeUpdate.fromJson(json),
    'current_model_update' => AcpCurrentModelUpdate.fromJson(json),
    'config_option_update' => AcpConfigOptionsUpdate.fromJson(json),
    'session_info_update' => AcpSessionInfoUpdate.fromJson(json),
    'usage_update' => AcpUsageUpdate.fromJson(json),
    _ => AcpUnknownSessionUpdate.fromJson(json),
  };

  /// Update discriminator.
  String get kind;
}

/// A live advisory. Each delivery is independent, even when the text matches.
final class AcpNoticeUpdate extends AcpSessionUpdate {
  /// Creates a live session notice.
  const AcpNoticeUpdate({
    required this.title,
    this.severity = 'info',
    this.description,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Decodes a live session notice.
  AcpNoticeUpdate.fromJson(AcpJsonMap json)
    : title = AcpJson.string(json, 'title') ?? '',
      severity = AcpJson.string(json, 'severity') ?? 'info',
      description = AcpJson.string(json, 'description'),
      meta = AcpJson.meta(json),
      extensions = AcpJson.extensions(json, const [
        'sessionUpdate',
        'title',
        'severity',
        'description',
      ]);

  /// Short plain-text summary.
  final String title;

  /// Agent-reported severity, including future values.
  final String severity;

  /// Optional supporting plain text.
  final String? description;
  @override
  String get kind => 'notice';
  @override
  final AcpJsonMap meta;
  @override
  final AcpJsonMap extensions;
}

/// One prompt the agent predicts the user will send next.
final class AcpPromptSuggestion implements AcpExtensible {
  /// Creates a prompt suggestion.
  const AcpPromptSuggestion({
    required this.prompt,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a suggestion; returns `null` when it carries no usable content.
  ///
  /// Agents may only send `text` and `resource_link` blocks to a client that
  /// advertised `session.promptSuggestions: {}`. A suggestion with any other
  /// block is skipped whole, since dropping a block changes what the prompt
  /// asks for, and so is one whose only content is blank text.
  static AcpPromptSuggestion? tryFromJson(AcpJsonMap json) {
    final blocks = AcpJson.objectList(json['prompt'], AcpContentBlock.fromJson);
    if (blocks.isEmpty ||
        blocks.any(
          (block) =>
              block is! AcpTextContent && block is! AcpResourceLinkContent,
        ) ||
        blocks.every(
          (block) => block is AcpTextContent && block.text.trim().isEmpty,
        )) {
      return null;
    }
    return AcpPromptSuggestion(
      prompt: List<AcpContentBlock>.unmodifiable(blocks),
      meta: AcpJson.meta(json),
      extensions: AcpJson.extensions(json, const ['prompt']),
    );
  }

  /// Prompt content, sendable unchanged as `session/prompt` content.
  final List<AcpContentBlock> prompt;

  /// Plain text of the suggestion, for display.
  String get text => [
    for (final block in prompt)
      if (block case AcpTextContent(:final text)) text,
  ].join();

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// Replaces the session's prompt suggestions (unstable).
///
/// An empty list withdraws every suggestion currently offered.
final class AcpPromptSuggestionsUpdate extends AcpSessionUpdate {
  /// Creates a prompt-suggestions update.
  const AcpPromptSuggestionsUpdate({
    required this.suggestions,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a prompt-suggestions update, ordered most likely first.
  factory AcpPromptSuggestionsUpdate.fromJson(AcpJsonMap json) =>
      AcpPromptSuggestionsUpdate(
        suggestions: List<AcpPromptSuggestion>.unmodifiable([
          for (final item in AcpJson.listField(json, 'suggestions') ?? const [])
            if (AcpJson.object(item) case final AcpJsonMap object)
              ?AcpPromptSuggestion.tryFromJson(object),
        ]),
        meta: AcpJson.meta(json),
        extensions: AcpJson.extensions(json, const [
          'sessionUpdate',
          'suggestions',
        ]),
      );

  /// Current suggestions, most likely first.
  final List<AcpPromptSuggestion> suggestions;

  @override
  String get kind => 'prompt_suggestions_update';

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// Where a session cursor sits relative to a timeline entity (unstable).
final class AcpCursorAnchor {
  /// Creates a cursor anchor.
  const AcpCursorAnchor({
    required this.type,
    required this.entityId,
    required this.position,
  });

  /// Parses an anchor; returns `null` when it names no entity.
  ///
  /// `user_message`, `agent_message`, `agent_thought` and `session_message`
  /// anchors name a `messageId`, `tool_call` a `toolCallId`, and
  /// `compaction` a `compactionId`. Unknown anchor types keep whichever of
  /// those ids they carry.
  static AcpCursorAnchor? tryFromJson(AcpJsonMap json) {
    final type = AcpJson.string(json, 'type');
    if (type == null || type.isEmpty) return null;
    final entityId = switch (type) {
      'tool_call' => AcpJson.identifier(json, 'toolCallId'),
      'compaction' => AcpJson.identifier(json, 'compactionId'),
      'user_message' ||
      'agent_message' ||
      'agent_thought' ||
      'session_message' => AcpJson.identifier(json, 'messageId'),
      _ =>
        AcpJson.identifier(json, 'messageId') ??
            AcpJson.identifier(json, 'toolCallId') ??
            AcpJson.identifier(json, 'compactionId'),
    };
    if (entityId == null || entityId.isEmpty) return null;
    return AcpCursorAnchor(
      type: type,
      entityId: entityId,
      // Kept verbatim: a missing or unknown side cannot be placed.
      position: AcpJson.string(json, 'position') ?? '',
    );
  }

  /// Anchor discriminator, for example `user_message` or `tool_call`.
  final String type;

  /// The message, tool call or compaction id the cursor is anchored to.
  final String entityId;

  /// `before` or `after` the entity; future values are kept verbatim, and
  /// a missing one is empty.
  final String position;

  /// Whether the history before the cursor includes the anchored entity.
  bool get isAfter => position == 'after';
}

/// A session cursor upsert (unstable `cursor_update`).
///
/// The first update for a cursor carries its anchor, which never changes.
/// `capabilities` has patch semantics: [hasCapabilities] is false when the
/// field was omitted (leave the stored value), and true with [canFork] and
/// [canRewind] false when it was `null` (clear) or an object without them.
final class AcpCursorUpdate extends AcpSessionUpdate {
  /// Creates a cursor update.
  const AcpCursorUpdate({
    required this.cursorId,
    this.anchor,
    this.hasCapabilities = false,
    this.canFork = false,
    this.canRewind = false,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a cursor update.
  factory AcpCursorUpdate.fromJson(AcpJsonMap json) {
    final anchor = AcpJson.objectField(json, 'anchor');
    final capabilities = AcpJson.objectField(json, 'capabilities');
    final fork = capabilities?['fork'];
    final rewind = capabilities?['rewind'];
    return AcpCursorUpdate(
      cursorId: AcpJson.identifier(json, 'cursorId') ?? '',
      anchor: anchor == null ? null : AcpCursorAnchor.tryFromJson(anchor),
      hasCapabilities: json.containsKey('capabilities'),
      canFork: fork != null && fork != false,
      canRewind: rewind != null && rewind != false,
      meta: AcpJson.meta(json),
      extensions: AcpJson.extensions(json, const [
        'sessionUpdate',
        'cursorId',
        'anchor',
        'capabilities',
      ]),
    );
  }

  /// Agent-owned cursor id, unique within the session.
  final String cursorId;

  /// Anchor, required on the first update for [cursorId].
  final AcpCursorAnchor? anchor;

  /// Whether this update replaces the cursor's capabilities.
  final bool hasCapabilities;

  /// Whether `session/fork` accepts this cursor, when [hasCapabilities].
  final bool canFork;

  /// Whether `session/rewind` accepts this cursor, when [hasCapabilities].
  final bool canRewind;

  @override
  String get kind => 'cursor_update';

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// The agent removed the history after a cursor (unstable `session_rewound`).
///
/// Sent for a `session/rewind` request before its response, and when the
/// agent rewinds on its own. Everything after the cursor's position is gone,
/// and so are the cursor itself and any cursor anchored to a removed entity.
final class AcpSessionRewoundUpdate extends AcpSessionUpdate {
  /// Creates a rewind report.
  const AcpSessionRewoundUpdate({
    required this.cursorId,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a rewind report.
  factory AcpSessionRewoundUpdate.fromJson(AcpJsonMap json) =>
      AcpSessionRewoundUpdate(
        cursorId: AcpJson.identifier(json, 'cursorId') ?? '',
        meta: AcpJson.meta(json),
        extensions: AcpJson.extensions(json, const [
          'sessionUpdate',
          'cursorId',
        ]),
      );

  /// The announced cursor that names the rewind point.
  final String cursorId;

  @override
  String get kind => 'session_rewound';

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// An ID-addressed plan, compaction, child announcement or directed message.
/// Retain field presence: explicit null clears a patch, omission preserves it.
final class AcpActivityUpdate extends AcpSessionUpdate {
  /// Preserves the update and its field presence for the timeline reducer.
  AcpActivityUpdate(AcpJsonMap value) : fields = AcpJson.immutableObject(value);

  /// Snapshot or patch as delivered by the agent.
  final AcpJsonMap fields;

  /// Whether MonkeyMux says that a rewind removed the subagent this
  /// announces. The chat it was launched in may have been opened since.
  bool get isOfRemovedSubagent =>
      kind == 'subagent_update' &&
      AcpJson.object(meta['monkeyssh'])?['removed'] == true;
  @override
  String get kind => fields['sessionUpdate']! as String;
  @override
  AcpJsonMap get meta => AcpJson.meta(fields);
  @override
  AcpJsonMap get extensions => const {};
}

/// A content chunk streamed for a user, agent, or thought message.
final class AcpContentChunkUpdate extends AcpSessionUpdate {
  /// Creates a content chunk update.
  const AcpContentChunkUpdate({
    required this.kind,
    required this.content,
    this.messageId,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a content chunk update.
  factory AcpContentChunkUpdate.fromJson(AcpJsonMap json) {
    final content =
        AcpJson.objectField(json, 'content') ??
        const <String, Object?>{'type': 'text', 'text': ''};
    return AcpContentChunkUpdate(
      kind: AcpJson.string(json, 'sessionUpdate') ?? 'unknown',
      content: AcpContentBlock.fromJson(content),
      messageId: AcpJson.identifier(json, 'messageId'),
      meta: AcpJson.meta(json),
      extensions: AcpJson.extensions(json, const [
        'sessionUpdate',
        'content',
        'messageId',
      ]),
    );
  }

  @override
  final String kind;

  /// Streamed content.
  final AcpContentBlock content;

  /// Identifier grouping chunks into one message.
  final String? messageId;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// Priority of an ACP plan entry.
extension type const AcpPlanPriority(String value) {
  /// High priority.
  static const high = AcpPlanPriority('high');

  /// Medium priority.
  static const medium = AcpPlanPriority('medium');

  /// Low priority.
  static const low = AcpPlanPriority('low');
}

/// Status of an ACP plan entry.
extension type const AcpPlanStatus(String value) {
  /// Work has not started.
  static const pending = AcpPlanStatus('pending');

  /// Work is active.
  static const inProgress = AcpPlanStatus('in_progress');

  /// Work is complete.
  static const completed = AcpPlanStatus('completed');
}

/// Maximum entries retained from one provider plan update.
const acpMaxPlanEntries = 200;

/// Maximum characters retained for one provider plan entry.
const acpMaxPlanEntryCharacters = 4096;

/// One task in an ACP execution plan.
final class AcpPlanEntry implements AcpExtensible {
  /// Creates a plan entry.
  const AcpPlanEntry({
    required this.content,
    required this.priority,
    required this.status,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a plan entry.
  factory AcpPlanEntry.fromJson(AcpJsonMap json) {
    final content = AcpJson.string(json, 'content') ?? '';
    return AcpPlanEntry(
      content: content.length <= acpMaxPlanEntryCharacters
          ? content
          : content.substring(0, acpMaxPlanEntryCharacters),
      priority: AcpPlanPriority(AcpJson.string(json, 'priority') ?? 'medium'),
      status: AcpPlanStatus(AcpJson.string(json, 'status') ?? 'pending'),
      meta: AcpJson.meta(json),
      extensions: AcpJson.extensions(json, const [
        'content',
        'priority',
        'status',
      ]),
    );
  }

  /// Human-readable task content.
  final String content;

  /// Task priority.
  final AcpPlanPriority priority;

  /// Task status.
  final AcpPlanStatus status;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// Complete replacement of an agent execution plan.
final class AcpPlanUpdate extends AcpSessionUpdate {
  /// Creates a plan update.
  const AcpPlanUpdate({
    this.entries = const <AcpPlanEntry>[],
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a plan update.
  factory AcpPlanUpdate.fromJson(AcpJsonMap json) => AcpPlanUpdate(
    entries: AcpJson.objectList(
      json['entries'],
      AcpPlanEntry.fromJson,
      limit: acpMaxPlanEntries,
    ),
    meta: AcpJson.meta(json),
    extensions: AcpJson.extensions(json, const ['sessionUpdate', 'entries']),
  );

  @override
  String get kind => 'plan';

  /// Complete plan entries.
  final List<AcpPlanEntry> entries;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// Forward-compatible ACP tool kind.
extension type const AcpToolKind(String value) {
  /// File or data read.
  static const read = AcpToolKind('read');

  /// File or content edit.
  static const edit = AcpToolKind('edit');

  /// File or data deletion.
  static const delete = AcpToolKind('delete');

  /// File move or rename.
  static const move = AcpToolKind('move');

  /// Search operation.
  static const search = AcpToolKind('search');

  /// Command execution.
  static const execute = AcpToolKind('execute');

  /// Internal reasoning.
  static const think = AcpToolKind('think');

  /// External data fetch.
  static const fetch = AcpToolKind('fetch');

  /// Session mode switch.
  static const switchMode = AcpToolKind('switch_mode');

  /// Other tool category.
  static const other = AcpToolKind('other');
}

/// Forward-compatible ACP tool-call status.
extension type const AcpToolStatus(String value) {
  /// Waiting to start or for approval.
  static const pending = AcpToolStatus('pending');

  /// Currently executing.
  static const inProgress = AcpToolStatus('in_progress');

  /// Started, suspended until resumed (ACP v2 background work).
  static const paused = AcpToolStatus('paused');

  /// Completed successfully.
  static const completed = AcpToolStatus('completed');

  /// Failed.
  static const failed = AcpToolStatus('failed');

  /// Provider extension for cancellation.
  static const cancelled = AcpToolStatus('cancelled');
}

/// A file location associated with a tool call.
final class AcpToolLocation implements AcpExtensible {
  /// Creates a tool location.
  const AcpToolLocation({
    required this.path,
    this.line,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a tool location.
  factory AcpToolLocation.fromJson(AcpJsonMap json) => AcpToolLocation(
    path: AcpJson.string(json, 'path') ?? '',
    line: AcpJson.integer(json, 'line'),
    meta: AcpJson.meta(json),
    extensions: AcpJson.extensions(json, const ['path', 'line']),
  );

  /// Absolute file path.
  final String path;

  /// Optional zero-based or provider-defined line number.
  final int? line;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// Base class for content attached to an ACP tool call.
sealed class AcpToolContent implements AcpExtensible {
  const AcpToolContent();

  /// Parses tool-call content.
  factory AcpToolContent.fromJson(AcpJsonMap json) =>
      switch (AcpJson.string(json, 'type')) {
        'content' => AcpToolContentBlock.fromJson(json),
        'text' ||
        'image' ||
        'audio' ||
        'resource' ||
        'resource_link' => AcpToolContentBlock.fromJson(json),
        'diff' => AcpToolDiff.fromJson(json),
        'terminal' => AcpToolTerminal.fromJson(json),
        'session'
            when AcpJson.identifier(json, 'sessionId')?.isNotEmpty ?? false =>
          AcpToolSessionReference.fromJson(json),
        _ => AcpUnknownToolContent.fromJson(json),
      };

  /// Tool content discriminator.
  String get type;
}

/// A standard content block attached to a tool call.
final class AcpToolContentBlock extends AcpToolContent {
  /// Creates tool content.
  const AcpToolContentBlock({
    required this.content,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses tool content.
  factory AcpToolContentBlock.fromJson(AcpJsonMap json) {
    final raw =
        AcpJson.objectField(json, 'content') ??
        (AcpJson.string(json, 'type') == 'content'
            ? const <String, Object?>{'type': 'text', 'text': ''}
            : json);
    return AcpToolContentBlock(
      content: AcpContentBlock.fromJson(raw),
      meta: AcpJson.meta(json),
      extensions: AcpJson.extensions(json, const ['type', 'content']),
    );
  }

  @override
  String get type => 'content';

  /// Attached display content.
  final AcpContentBlock content;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// One file-level change in an ACP v2 `diff` tool call content block.
@immutable
final class AcpDiffChange implements AcpExtensible {
  /// Creates a diff change descriptor.
  const AcpDiffChange({
    required this.operation,
    required this.path,
    this.oldPath,
    this.fileType,
    this.mimeType,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a diff change descriptor.
  factory AcpDiffChange.fromJson(AcpJsonMap json) => AcpDiffChange(
    operation: AcpJson.string(json, 'operation') ?? '',
    path: AcpJson.string(json, 'path') ?? '',
    oldPath: AcpJson.string(json, 'oldPath'),
    fileType: AcpJson.string(json, 'fileType'),
    mimeType: AcpJson.string(json, 'mimeType'),
    meta: AcpJson.meta(json),
    extensions: AcpJson.extensions(json, const [
      'operation',
      'path',
      'oldPath',
      'fileType',
      'mimeType',
    ]),
  );

  /// Change operation: `add`, `delete`, `modify`, `move`, `copy`, or future.
  final String operation;

  /// Target file path.
  final String path;

  /// Previous path for `move` or `copy` operations.
  final String? oldPath;

  /// Optional file type (`text`, `binary`, `directory`, `symlink`).
  final String? fileType;

  /// Optional MIME type.
  final String? mimeType;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpDiffChange &&
          operation == other.operation &&
          path == other.path &&
          oldPath == other.oldPath &&
          fileType == other.fileType &&
          mimeType == other.mimeType &&
          const DeepCollectionEquality().equals(meta, other.meta) &&
          const DeepCollectionEquality().equals(extensions, other.extensions);

  @override
  int get hashCode => Object.hash(
    operation,
    path,
    oldPath,
    fileType,
    mimeType,
    const DeepCollectionEquality().hash(meta),
    const DeepCollectionEquality().hash(extensions),
  );
}

/// Optional textual patch attached to an ACP v2 `diff` tool call content block.
@immutable
final class AcpDiffPatch implements AcpExtensible {
  /// Creates a diff patch payload.
  const AcpDiffPatch({
    required this.format,
    required this.text,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a diff patch payload.
  factory AcpDiffPatch.fromJson(AcpJsonMap json) => AcpDiffPatch(
    format: AcpJson.string(json, 'format') ?? 'git_patch',
    text: AcpJson.string(json, 'text') ?? '',
    meta: AcpJson.meta(json),
    extensions: AcpJson.extensions(json, const ['format', 'text']),
  );

  /// Patch format discriminator (for example `git_patch`).
  final String format;

  /// Raw patch text.
  final String text;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpDiffPatch &&
          format == other.format &&
          text == other.text &&
          const DeepCollectionEquality().equals(meta, other.meta) &&
          const DeepCollectionEquality().equals(extensions, other.extensions);

  @override
  int get hashCode => Object.hash(
    format,
    text,
    const DeepCollectionEquality().hash(meta),
    const DeepCollectionEquality().hash(extensions),
  );
}

/// The [AcpDiffPatch.format] of [AcpToolDiff.leftOut].
const kAcpLeftOutDiffFormat = 'monkeymux_left_out';

/// A file diff attached to a tool call (supports both v1 `path`/`oldText`/
/// `newText` and v2 `changes` + optional `patch`).
@immutable
final class AcpToolDiff extends AcpToolContent {
  /// Creates a tool diff.
  const AcpToolDiff({
    required this.path,
    required this.newText,
    this.oldText,
    this.changes = const <AcpDiffChange>[],
    this.patch,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Stands for a diff of the file at [path], or of all in [changes], that is
  /// too large to keep.
  factory AcpToolDiff.leftOut(
    String path, {
    List<AcpDiffChange> changes = const [],
  }) => AcpToolDiff(
    path: path,
    newText: '',
    patch: const AcpDiffPatch(format: kAcpLeftOutDiffFormat, text: ''),
    changes: List.unmodifiable([
      for (final change in changes)
        AcpDiffChange(
          operation: change.operation,
          path: change.path,
          oldPath: change.oldPath,
        ),
    ]),
  );

  /// Parses a tool diff.
  factory AcpToolDiff.fromJson(AcpJsonMap json) {
    final changes = json['changes'] is List
        ? AcpJson.objectList(json['changes'], AcpDiffChange.fromJson)
        : const <AcpDiffChange>[];
    final rawPatch = AcpJson.objectField(json, 'patch');
    final patch = rawPatch == null ? null : AcpDiffPatch.fromJson(rawPatch);
    final explicitPath = AcpJson.string(json, 'path');
    return AcpToolDiff(
      path: explicitPath ?? (changes.isNotEmpty ? changes.first.path : ''),
      oldText: AcpJson.string(json, 'oldText'),
      newText: AcpJson.string(json, 'newText') ?? '',
      changes: changes,
      patch: patch,
      meta: AcpJson.meta(json),
      extensions: AcpJson.extensions(json, const [
        'type',
        'path',
        'oldText',
        'newText',
        'changes',
        'patch',
      ]),
    );
  }

  @override
  String get type => 'diff';

  /// Modified file path (for v2 diffs without an explicit top-level `path`,
  /// falls back to the first entry in [changes]).
  final String path;

  /// Previous file text (v1), or `null` for a new file or v2 diff.
  final String? oldText;

  /// New file text (v1), or empty for v2 diffs.
  final String newText;

  /// Structured file changes (ACP v2).
  final List<AcpDiffChange> changes;

  /// Optional textual patch (ACP v2).
  final AcpDiffPatch? patch;

  /// Whether this diff carries ACP v2 structured `changes` or `patch`.
  bool get isV2 => changes.isNotEmpty || patch != null;

  /// Whether this is an [AcpToolDiff.leftOut].
  bool get isLeftOut => patch?.format == kAcpLeftOutDiffFormat;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpToolDiff &&
          path == other.path &&
          oldText == other.oldText &&
          newText == other.newText &&
          patch == other.patch &&
          const ListEquality<AcpDiffChange>().equals(changes, other.changes) &&
          const DeepCollectionEquality().equals(meta, other.meta) &&
          const DeepCollectionEquality().equals(extensions, other.extensions);

  @override
  int get hashCode => Object.hash(
    path,
    oldText,
    newText,
    patch,
    const ListEquality<AcpDiffChange>().hash(changes),
    const DeepCollectionEquality().hash(meta),
    const DeepCollectionEquality().hash(extensions),
  );
}

/// A client terminal attached to a tool call.
final class AcpToolTerminal extends AcpToolContent {
  /// Creates terminal tool content.
  const AcpToolTerminal({
    required this.terminalId,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses terminal tool content.
  factory AcpToolTerminal.fromJson(AcpJsonMap json) => AcpToolTerminal(
    terminalId: AcpJson.identifier(json, 'terminalId') ?? '',
    meta: AcpJson.meta(json),
    extensions: AcpJson.extensions(json, const ['type', 'terminalId']),
  );

  @override
  String get type => 'terminal';

  /// Client terminal identifier.
  final String terminalId;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// A display-only link from a tool call to a session it operates on, such as
/// a subagent it launched, messages or waits on. It grants no controls.
final class AcpToolSessionReference extends AcpToolContent {
  /// Creates a session reference.
  const AcpToolSessionReference({
    required this.sessionId,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a session reference.
  factory AcpToolSessionReference.fromJson(AcpJsonMap json) =>
      AcpToolSessionReference(
        sessionId: AcpJson.identifier(json, 'sessionId') ?? '',
        meta: AcpJson.meta(json),
        extensions: AcpJson.extensions(json, const ['type', 'sessionId']),
      );

  @override
  String get type => 'session';

  /// The referenced session.
  final String sessionId;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// Unknown tool content retained for future protocol versions.
final class AcpUnknownToolContent extends AcpToolContent {
  /// Creates unknown tool content.
  const AcpUnknownToolContent({
    required this.type,
    required this.raw,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses unknown tool content.
  factory AcpUnknownToolContent.fromJson(AcpJsonMap json) =>
      AcpUnknownToolContent(
        type: AcpJson.string(json, 'type') ?? 'unknown',
        raw: AcpJson.immutableObject(json),
        meta: AcpJson.meta(json),
        extensions: AcpJson.extensions(json, const ['type']),
      );

  @override
  final String type;

  /// Complete unrecognized object.
  final AcpJsonMap raw;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// Creation or partial update of an ACP tool call.
final class AcpToolCallUpdate extends AcpSessionUpdate {
  /// Creates a tool-call update.
  const AcpToolCallUpdate({
    required this.toolCallId,
    this.isInitial = false,
    this.title,
    this.name,
    this.reason,
    this.toolKind,
    this.status,
    this.content,
    this.locations,
    this.rawInput,
    this.rawOutput,
    this.hasCapabilities = false,
    this.canCancel = false,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a tool-call creation or update.
  factory AcpToolCallUpdate.fromJson(
    AcpJsonMap json, {
    bool isInitial = false,
  }) {
    final toolKind = AcpJson.string(json, 'kind');
    final status = AcpJson.string(json, 'status');
    final hasCapabilities = json.containsKey('capabilities');
    final capabilities = AcpJson.objectField(json, 'capabilities');
    final cancel = capabilities?['cancel'];
    String? reason;
    for (final key in const [
      'reason',
      'explanation',
      'justification',
      'description',
    ]) {
      final candidate = AcpJson.string(json, key)?.trim();
      if (candidate != null && candidate.isNotEmpty) {
        reason = candidate;
        break;
      }
    }
    return AcpToolCallUpdate(
      toolCallId: AcpJson.identifier(json, 'toolCallId') ?? '',
      isInitial: isInitial,
      title: AcpJson.string(json, 'title'),
      name: AcpJson.string(json, 'name'),
      reason: reason,
      toolKind: toolKind == null ? null : AcpToolKind(toolKind),
      status: status == null ? null : AcpToolStatus(status),
      content: json['content'] is List
          ? AcpJson.objectList(json['content'], AcpToolContent.fromJson)
          : null,
      locations: json['locations'] is List
          ? AcpJson.objectList(json['locations'], AcpToolLocation.fromJson)
          : null,
      rawInput: json['rawInput'],
      rawOutput: json['rawOutput'],
      hasCapabilities: hasCapabilities,
      canCancel: cancel != null && cancel != false,
      meta: AcpJson.meta(json),
      extensions: AcpJson.extensions(json, const [
        'sessionUpdate',
        'toolCallId',
        'title',
        'name',
        'reason',
        'explanation',
        'justification',
        'description',
        'kind',
        'status',
        'content',
        'locations',
        'rawInput',
        'rawOutput',
        'capabilities',
      ]),
    );
  }

  @override
  String get kind => isInitial ? 'tool_call' : 'tool_call_update';

  /// Tool-call identifier.
  final String toolCallId;

  /// Whether this update creates the tool call.
  final bool isInitial;

  /// Optional title replacement.
  final String? title;

  /// Optional machine-readable tool name, such as `Bash`.
  final String? name;

  /// Optional host-provided human-readable reason or intent for this tool call
  /// (never logged).
  final String? reason;

  /// Optional tool kind replacement.
  final AcpToolKind? toolKind;

  /// Optional status replacement.
  final AcpToolStatus? status;

  /// Optional complete content replacement.
  final List<AcpToolContent>? content;

  /// Optional complete location replacement.
  final List<AcpToolLocation>? locations;

  /// Opaque raw tool input.
  final Object? rawInput;

  /// Opaque raw tool output.
  final Object? rawOutput;

  /// Whether this update included a `capabilities` patch field (ACP v2).
  final bool hasCapabilities;

  /// Whether `tool_call/cancel` is allowed while [hasCapabilities] is true.
  final bool canCancel;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// Forward-compatible ACP v2 session execution state (`state_update`).
extension type const AcpSessionExecutionState(String value) {
  /// The agent is actively working on foreground work.
  static const running = AcpSessionExecutionState('running');

  /// No foreground work is running.
  static const idle = AcpSessionExecutionState('idle');

  /// The agent is blocked waiting on client/user action.
  static const requiresAction = AcpSessionExecutionState('requires_action');

  /// Unknown or unrecognized state.
  static const unknown = AcpSessionExecutionState('unknown');

  /// Normalizes a wire state string; unrecognized values become [unknown].
  static AcpSessionExecutionState fromWire(String? value) => switch (value) {
    'running' => running,
    'idle' => idle,
    'requires_action' => requiresAction,
    _ => unknown,
  };
}

/// Reference to active background work reported in an ACP v2 `state_update`.
@immutable
final class AcpBackgroundWorkRef implements AcpExtensible {
  /// Creates a background work reference.
  const AcpBackgroundWorkRef({
    required this.type,
    required this.id,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a background work reference.
  factory AcpBackgroundWorkRef.fromJson(AcpJsonMap json) {
    final type = AcpJson.string(json, 'type') ?? 'unknown';
    final id = switch (type) {
      'terminal' => AcpJson.identifier(json, 'terminalId') ?? '',
      'tool_call' => AcpJson.identifier(json, 'toolCallId') ?? '',
      'subagent' => AcpJson.identifier(json, 'sessionId') ?? '',
      _ =>
        AcpJson.identifier(json, 'terminalId') ??
            AcpJson.identifier(json, 'toolCallId') ??
            AcpJson.identifier(json, 'sessionId') ??
            AcpJson.identifier(json, 'id') ??
            '',
    };
    return AcpBackgroundWorkRef(
      type: type,
      id: id,
      meta: AcpJson.meta(json),
      extensions: AcpJson.extensions(json, const [
        'type',
        'terminalId',
        'toolCallId',
        'sessionId',
        'id',
      ]),
    );
  }

  /// Background work kind (`terminal`, `tool_call`, `subagent`, or future).
  final String type;

  /// Referenced entity identifier (`terminalId`, `toolCallId`, or `sessionId`).
  final String id;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpBackgroundWorkRef &&
          type == other.type &&
          id == other.id &&
          const DeepCollectionEquality().equals(meta, other.meta) &&
          const DeepCollectionEquality().equals(extensions, other.extensions);

  @override
  int get hashCode => Object.hash(
    type,
    id,
    const DeepCollectionEquality().hash(meta),
    const DeepCollectionEquality().hash(extensions),
  );
}

/// Structured error reported on an ACP v2 idle `state_update`.
final class AcpStateError implements AcpExtensible {
  /// Creates a state error.
  const AcpStateError({
    required this.code,
    required this.message,
    this.data,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a state error.
  factory AcpStateError.fromJson(AcpJsonMap json) => AcpStateError(
    code: AcpJson.integer(json, 'code') ?? -32603,
    message: AcpJson.string(json, 'message') ?? '',
    data: json['data'],
    meta: AcpJson.meta(json),
    extensions: AcpJson.extensions(json, const ['code', 'message', 'data']),
  );

  /// JSON-RPC error code.
  final int code;

  /// Human-readable error message.
  final String message;

  /// Optional structured error data.
  final Object? data;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// ACP v2 `state_update` reporting aggregate session execution state.
final class AcpStateUpdate extends AcpSessionUpdate {
  /// Creates a state update.
  const AcpStateUpdate({
    required this.state,
    this.stopReason,
    this.error,
    this.usage,
    this.background,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a `state_update`.
  factory AcpStateUpdate.fromJson(AcpJsonMap json) {
    final rawStopReason = AcpJson.string(json, 'stopReason');
    final rawError = AcpJson.objectField(json, 'error');
    final rawBackground = json['background'];
    return AcpStateUpdate(
      state: AcpSessionExecutionState.fromWire(AcpJson.string(json, 'state')),
      stopReason: rawStopReason == null ? null : AcpStopReason(rawStopReason),
      error: rawError == null ? null : AcpStateError.fromJson(rawError),
      usage: AcpTokenUsage.tryFromJson(json['usage']),
      background: rawBackground is List
          ? AcpJson.objectList(rawBackground, AcpBackgroundWorkRef.fromJson)
          : null,
      meta: AcpJson.meta(json),
      extensions: AcpJson.extensions(json, const [
        'sessionUpdate',
        'state',
        'stopReason',
        'error',
        'usage',
        'background',
      ]),
    );
  }

  @override
  String get kind => 'state_update';

  /// Aggregate session execution state.
  final AcpSessionExecutionState state;

  /// Optional stop reason when [state] is [AcpSessionExecutionState.idle].
  final AcpStopReason? stopReason;

  /// Optional error details when [stopReason] is [AcpStopReason.error].
  final AcpStateError? error;

  /// Optional token usage summary (ACP v2 unstable).
  final AcpTokenUsage? usage;

  /// Active background work items, or `null` when not reported by the agent.
  final List<AcpBackgroundWorkRef>? background;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// ACP v2 whole-message upsert (`user_message`, `agent_message`, `agent_thought`).
///
/// Follows three-state semantics for [content]: when [hasContent] is `false`,
/// existing content is left unchanged; when [hasContent] is `true` and
/// [content] is empty (`null` or `[]`), accumulated content is cleared;
/// otherwise [content] replaces the message's content.
final class AcpMessageUpdate extends AcpSessionUpdate {
  /// Creates a whole-message upsert.
  const AcpMessageUpdate({
    required this.kind,
    required this.messageId,
    this.hasContent = false,
    this.content = const <AcpContentBlock>[],
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a whole-message upsert.
  factory AcpMessageUpdate.fromJson(AcpJsonMap json) {
    final hasContent = json.containsKey('content');
    final rawContent = json['content'];
    return AcpMessageUpdate(
      kind: AcpJson.string(json, 'sessionUpdate') ?? 'unknown',
      messageId: AcpJson.identifier(json, 'messageId') ?? '',
      hasContent: hasContent,
      content: rawContent is List
          ? AcpJson.objectList(rawContent, AcpContentBlock.fromJson)
          : const <AcpContentBlock>[],
      meta: AcpJson.meta(json),
      extensions: AcpJson.extensions(json, const [
        'sessionUpdate',
        'messageId',
        'content',
      ]),
    );
  }

  @override
  final String kind;

  /// Message identifier (unique per message kind within a session).
  final String messageId;

  /// Whether `content` was present on the wire (including explicit `null`).
  final bool hasContent;

  /// Replacement content blocks when [hasContent] is true.
  final List<AcpContentBlock> content;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// ACP v2 incremental tool-call content append (`tool_call_content_chunk`).
final class AcpToolCallContentChunkUpdate extends AcpSessionUpdate {
  /// Creates a tool-call content chunk update.
  const AcpToolCallContentChunkUpdate({
    required this.toolCallId,
    required this.content,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a `tool_call_content_chunk`.
  factory AcpToolCallContentChunkUpdate.fromJson(AcpJsonMap json) {
    final raw =
        AcpJson.objectField(json, 'content') ??
        const <String, Object?>{'type': 'unknown'};
    return AcpToolCallContentChunkUpdate(
      toolCallId: AcpJson.identifier(json, 'toolCallId') ?? '',
      content: AcpToolContent.fromJson(raw),
      meta: AcpJson.meta(json),
      extensions: AcpJson.extensions(json, const [
        'sessionUpdate',
        'toolCallId',
        'content',
      ]),
    );
  }

  @override
  String get kind => 'tool_call_content_chunk';

  /// Target tool-call identifier.
  final String toolCallId;

  /// Content item to append to the tool call.
  final AcpToolContent content;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// Dimensions of an ACP v2 agent-owned display terminal.
@immutable
final class AcpTerminalSize {
  /// Creates terminal dimensions.
  const AcpTerminalSize({required this.cols, required this.rows});

  /// Parses terminal dimensions, or returns `null` when invalid.
  static AcpTerminalSize? tryFromJson(AcpJsonMap json) {
    final cols = AcpJson.integer(json, 'cols');
    final rows = AcpJson.integer(json, 'rows');
    if (cols == null || rows == null || cols <= 0 || rows <= 0) return null;
    return AcpTerminalSize(cols: cols, rows: rows);
  }

  /// Columns.
  final int cols;

  /// Rows.
  final int rows;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpTerminalSize && cols == other.cols && rows == other.rows;

  @override
  int get hashCode => Object.hash(cols, rows);
}

/// Exit status of an ACP v2 agent-owned display terminal.
@immutable
final class AcpDisplayTerminalExitStatus implements AcpExtensible {
  /// Creates a terminal exit status.
  const AcpDisplayTerminalExitStatus({
    this.exitCode,
    this.signal,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a terminal exit status.
  factory AcpDisplayTerminalExitStatus.fromJson(AcpJsonMap json) =>
      AcpDisplayTerminalExitStatus(
        exitCode: AcpJson.integer(json, 'exitCode'),
        signal: AcpJson.string(json, 'signal'),
        meta: AcpJson.meta(json),
        extensions: AcpJson.extensions(json, const ['exitCode', 'signal']),
      );

  /// Signed exit code, or `null` if exited by signal.
  final int? exitCode;

  /// Terminating signal name, or `null`.
  final String? signal;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpDisplayTerminalExitStatus &&
          exitCode == other.exitCode &&
          signal == other.signal &&
          const DeepCollectionEquality().equals(meta, other.meta) &&
          const DeepCollectionEquality().equals(extensions, other.extensions);

  @override
  int get hashCode => Object.hash(
    exitCode,
    signal,
    const DeepCollectionEquality().hash(meta),
    const DeepCollectionEquality().hash(extensions),
  );
}

/// ACP v2 agent-owned display terminal upsert (`terminal_update`).
///
/// All optional fields follow three-state patch semantics: `has* == false`
/// leaves the prior value intact, `has* == true` with a `null` value clears it.
final class AcpTerminalUpdate extends AcpSessionUpdate {
  /// Creates a terminal update.
  const AcpTerminalUpdate({
    required this.terminalId,
    this.command,
    this.hasCommand = false,
    this.cwd,
    this.hasCwd = false,
    this.size,
    this.hasSize = false,
    this.outputBase64,
    this.hasOutput = false,
    this.exitStatus,
    this.hasExitStatus = false,
    this.canCancel = false,
    this.hasCapabilities = false,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a `terminal_update`.
  factory AcpTerminalUpdate.fromJson(AcpJsonMap json) {
    final sizeObj = AcpJson.objectField(json, 'size');
    final outputObj = AcpJson.objectField(json, 'output');
    final exitObj = AcpJson.objectField(json, 'exitStatus');
    final capabilities = AcpJson.objectField(json, 'capabilities');
    final cancel = capabilities?['cancel'];
    return AcpTerminalUpdate(
      terminalId: AcpJson.identifier(json, 'terminalId') ?? '',
      command: AcpJson.string(json, 'command'),
      hasCommand: json.containsKey('command'),
      cwd: AcpJson.string(json, 'cwd'),
      hasCwd: json.containsKey('cwd'),
      size: sizeObj == null ? null : AcpTerminalSize.tryFromJson(sizeObj),
      hasSize: json.containsKey('size'),
      outputBase64: outputObj == null
          ? null
          : AcpJson.string(outputObj, 'data'),
      hasOutput: json.containsKey('output'),
      exitStatus: exitObj == null
          ? null
          : AcpDisplayTerminalExitStatus.fromJson(exitObj),
      hasExitStatus: json.containsKey('exitStatus'),
      canCancel: cancel != null && cancel != false,
      hasCapabilities: json.containsKey('capabilities'),
      meta: AcpJson.meta(json),
      extensions: AcpJson.extensions(json, const [
        'sessionUpdate',
        'terminalId',
        'command',
        'cwd',
        'size',
        'output',
        'exitStatus',
        'capabilities',
      ]),
    );
  }

  @override
  String get kind => 'terminal_update';

  /// Terminal identifier.
  final String terminalId;

  /// Command line (never logged).
  final String? command;

  /// Whether `command` was present in the patch.
  final bool hasCommand;

  /// Working directory (never logged).
  final String? cwd;

  /// Whether `cwd` was present in the patch.
  final bool hasCwd;

  /// Terminal dimensions.
  final AcpTerminalSize? size;

  /// Whether `size` was present in the patch.
  final bool hasSize;

  /// Full base64 output snapshot replacement, or `null` when clearing.
  final String? outputBase64;

  /// Whether `output` was present in the patch.
  final bool hasOutput;

  /// Exit status, or `null` when clearing.
  final AcpDisplayTerminalExitStatus? exitStatus;

  /// Whether `exitStatus` was present in the patch.
  final bool hasExitStatus;

  /// Whether `terminal/cancel` is supported for this terminal.
  final bool canCancel;

  /// Whether `capabilities` was present in the patch.
  final bool hasCapabilities;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// ACP v2 incremental base64 output append (`terminal_output_chunk`).
final class AcpTerminalOutputChunkUpdate extends AcpSessionUpdate {
  /// Creates a terminal output chunk update.
  const AcpTerminalOutputChunkUpdate({
    required this.terminalId,
    required this.data,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a `terminal_output_chunk`.
  factory AcpTerminalOutputChunkUpdate.fromJson(AcpJsonMap json) =>
      AcpTerminalOutputChunkUpdate(
        terminalId: AcpJson.identifier(json, 'terminalId') ?? '',
        data: AcpJson.string(json, 'data') ?? '',
        meta: AcpJson.meta(json),
        extensions: AcpJson.extensions(json, const [
          'sessionUpdate',
          'terminalId',
          'data',
        ]),
      );

  @override
  String get kind => 'terminal_output_chunk';

  /// Target terminal identifier.
  final String terminalId;

  /// RFC 4648 base64 chunk to decode independently and append.
  final String data;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// ACP v2 replay completion marker (`replay_complete`).
final class AcpReplayCompleteUpdate extends AcpSessionUpdate {
  /// Creates a replay-complete update.
  const AcpReplayCompleteUpdate({
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a `replay_complete` update.
  factory AcpReplayCompleteUpdate.fromJson(AcpJsonMap json) =>
      AcpReplayCompleteUpdate(
        meta: AcpJson.meta(json),
        extensions: AcpJson.extensions(json, const ['sessionUpdate']),
      );

  @override
  String get kind => 'replay_complete';

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// Input metadata for an available slash command.
final class AcpCommandInput implements AcpExtensible {
  /// Creates slash-command input metadata.
  const AcpCommandInput({
    this.type = 'unstructured',
    this.hint,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses slash-command input metadata.
  factory AcpCommandInput.fromJson(AcpJsonMap json) => AcpCommandInput(
    type: AcpJson.string(json, 'type') ?? 'unstructured',
    hint: AcpJson.string(json, 'hint'),
    meta: AcpJson.meta(json),
    extensions: AcpJson.extensions(json, const ['type', 'hint']),
  );

  /// Input discriminator (`unstructured` in v1, `text` in v2).
  final String type;

  /// Placeholder hint.
  final String? hint;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// An available ACP slash command.
final class AcpAvailableCommand implements AcpExtensible {
  /// Creates an available command.
  const AcpAvailableCommand({
    required this.name,
    required this.description,
    this.input,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses an available command.
  factory AcpAvailableCommand.fromJson(AcpJsonMap json) {
    final input = AcpJson.objectField(json, 'input');
    return AcpAvailableCommand(
      name: AcpJson.string(json, 'name') ?? '',
      description: AcpJson.string(json, 'description') ?? '',
      input: input == null ? null : AcpCommandInput.fromJson(input),
      meta: AcpJson.meta(json),
      extensions: AcpJson.extensions(json, const [
        'type',
        'name',
        'description',
        'input',
      ]),
    );
  }

  /// Command name without a slash.
  final String name;

  /// Command description.
  final String description;

  /// Optional command input metadata.
  final AcpCommandInput? input;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// Complete replacement of available commands.
final class AcpAvailableCommandsUpdate extends AcpSessionUpdate {
  /// Creates an available-commands update.
  const AcpAvailableCommandsUpdate({
    this.commands = const <AcpAvailableCommand>[],
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses an available-commands update.
  factory AcpAvailableCommandsUpdate.fromJson(AcpJsonMap json) =>
      AcpAvailableCommandsUpdate(
        commands: AcpJson.objectList(
          json['availableCommands'],
          AcpAvailableCommand.fromJson,
        ),
        meta: AcpJson.meta(json),
        extensions: AcpJson.extensions(json, const [
          'sessionUpdate',
          'availableCommands',
        ]),
      );

  @override
  String get kind => 'available_commands_update';

  /// Currently available commands.
  final List<AcpAvailableCommand> commands;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// Notification that the legacy session mode changed.
final class AcpCurrentModeUpdate extends AcpSessionUpdate {
  /// Creates a mode update.
  const AcpCurrentModeUpdate({
    required this.modeId,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a mode update.
  factory AcpCurrentModeUpdate.fromJson(AcpJsonMap json) =>
      AcpCurrentModeUpdate(
        modeId:
            AcpJson.identifier(json, 'currentModeId') ??
            AcpJson.identifier(json, 'modeId') ??
            '',
        meta: AcpJson.meta(json),
        extensions: AcpJson.extensions(json, const [
          'sessionUpdate',
          'currentModeId',
          'modeId',
        ]),
      );

  @override
  String get kind => 'current_mode_update';

  /// Active mode identifier.
  final String modeId;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// Provider extension indicating that the legacy model changed.
final class AcpCurrentModelUpdate extends AcpSessionUpdate {
  /// Creates a model update.
  const AcpCurrentModelUpdate({
    required this.modelId,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a model update.
  factory AcpCurrentModelUpdate.fromJson(AcpJsonMap json) =>
      AcpCurrentModelUpdate(
        modelId:
            AcpJson.identifier(json, 'currentModelId') ??
            AcpJson.identifier(json, 'modelId') ??
            '',
        meta: AcpJson.meta(json),
        extensions: AcpJson.extensions(json, const [
          'sessionUpdate',
          'currentModelId',
          'modelId',
        ]),
      );

  @override
  String get kind => 'current_model_update';

  /// Active model identifier.
  final String modelId;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// Complete replacement of generic session configuration.
final class AcpConfigOptionsUpdate extends AcpSessionUpdate {
  /// Creates a configuration update.
  const AcpConfigOptionsUpdate({
    this.options = const <AcpSessionConfigOption>[],
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a configuration update.
  factory AcpConfigOptionsUpdate.fromJson(AcpJsonMap json) =>
      AcpConfigOptionsUpdate(
        options: AcpJson.objectList(
          json['configOptions'],
          AcpSessionConfigOption.fromJson,
        ),
        meta: AcpJson.meta(json),
        extensions: AcpJson.extensions(json, const [
          'sessionUpdate',
          'configOptions',
        ]),
      );

  @override
  String get kind => 'config_option_update';

  /// Complete configuration state.
  final List<AcpSessionConfigOption> options;

  /// The change another device sharing the chat asked for, when the bridge
  /// sent this update to pass on the agent's answer to it. An agent that
  /// applies a change at the end of the turn answers with the old value, so
  /// [options] alone would not show what was chosen.
  ({String configId, Object value})? get requestedConfig {
    final requested = AcpJson.object(
      AcpJson.object(meta['monkeyssh'])?['requestedConfig'],
    );
    final configId = requested?['configId'];
    final value = requested?['value'];
    if (configId is! String || configId.isEmpty || value == null) return null;
    return (configId: configId, value: value);
  }

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// Partial session metadata update.
final class AcpSessionInfoUpdate extends AcpSessionUpdate {
  /// Creates a session information update.
  const AcpSessionInfoUpdate({
    this.title,
    this.hasTitle = false,
    this.updatedAt,
    this.hasUpdatedAt = false,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a session information update while preserving explicit `null`.
  factory AcpSessionInfoUpdate.fromJson(AcpJsonMap json) {
    final rawUpdatedAt = AcpJson.string(json, 'updatedAt');
    return AcpSessionInfoUpdate(
      title: AcpJson.string(json, 'title'),
      hasTitle: json.containsKey('title'),
      updatedAt: rawUpdatedAt == null ? null : DateTime.tryParse(rawUpdatedAt),
      hasUpdatedAt: json.containsKey('updatedAt'),
      meta: AcpJson.meta(json),
      extensions: AcpJson.extensions(json, const [
        'sessionUpdate',
        'title',
        'updatedAt',
      ]),
    );
  }

  @override
  String get kind => 'session_info_update';

  /// New title, or `null` when clearing it.
  final String? title;

  /// Whether the update contained the title field.
  final bool hasTitle;

  /// Updated ISO-8601 timestamp, or `null` when cleared or unparseable.
  final DateTime? updatedAt;

  /// Whether the update contained the `updatedAt` field.
  final bool hasUpdatedAt;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// Context-window update, with optional cumulative cost in [extensions].
final class AcpUsageUpdate extends AcpSessionUpdate {
  /// Creates a usage update.
  const AcpUsageUpdate({
    required this.used,
    required this.size,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a usage update.
  factory AcpUsageUpdate.fromJson(AcpJsonMap json) => AcpUsageUpdate(
    used: AcpJson.integer(json, 'used') ?? 0,
    size: AcpJson.integer(json, 'size') ?? 0,
    meta: AcpJson.meta(json),
    extensions: AcpJson.extensions(json, const [
      'sessionUpdate',
      'used',
      'size',
    ]),
  );

  @override
  String get kind => 'usage_update';

  /// Tokens currently in context.
  final int used;

  /// Total context-window tokens.
  final int size;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// Unknown update retained for future protocol versions.
final class AcpUnknownSessionUpdate extends AcpSessionUpdate {
  /// Creates an unknown session update.
  const AcpUnknownSessionUpdate({
    required this.kind,
    required this.raw,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses an unknown session update.
  factory AcpUnknownSessionUpdate.fromJson(AcpJsonMap json) =>
      AcpUnknownSessionUpdate(
        kind: AcpJson.string(json, 'sessionUpdate') ?? 'unknown',
        raw: AcpJson.immutableObject(json),
        meta: AcpJson.meta(json),
        extensions: AcpJson.extensions(json, const ['sessionUpdate']),
      );

  @override
  final String kind;

  /// Complete unrecognized update.
  final AcpJsonMap raw;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// A typed `session/update` notification.
final class AcpSessionNotification implements AcpExtensible {
  /// Creates a session notification.
  const AcpSessionNotification({
    required this.sessionId,
    required this.update,
    this.isReplay = false,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a session notification.
  factory AcpSessionNotification.fromJson(
    AcpJsonMap json, {
    bool isReplay = false,
  }) {
    final update =
        AcpJson.objectField(json, 'update') ??
        const <String, Object?>{'sessionUpdate': 'unknown'};
    return AcpSessionNotification(
      isReplay: isReplay,
      sessionId: AcpJson.identifier(json, 'sessionId') ?? '',
      update: AcpSessionUpdate.fromJson(update),
      meta: AcpJson.meta(json),
      extensions: AcpJson.extensions(json, const ['sessionId', 'update']),
    );
  }

  /// Historical bridge output can populate the transcript without confirming activity.
  final bool isReplay;

  /// Key in [meta] of [heldFor], in milliseconds.
  static const heldMsMetaKey = 'monkeymux/heldMs';

  /// How long MonkeyMux held this update back because nobody could see it. What
  /// the app times, such as a tool, began or ended that much earlier.
  Duration get heldFor => switch (meta[heldMsMetaKey]) {
    final int held when held > 0 => Duration(milliseconds: held),
    _ => Duration.zero,
  };

  /// Session receiving the update.
  final String sessionId;

  /// Parsed update.
  final AcpSessionUpdate update;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// Forward-compatible permission-option kind.
extension type const AcpPermissionOptionKind(String value) {
  /// Allow this operation once.
  static const allowOnce = AcpPermissionOptionKind('allow_once');

  /// Always allow matching operations.
  static const allowAlways = AcpPermissionOptionKind('allow_always');

  /// Reject this operation once.
  static const rejectOnce = AcpPermissionOptionKind('reject_once');

  /// Always reject matching operations.
  static const rejectAlways = AcpPermissionOptionKind('reject_always');
}

/// Security warning metadata attached to a permission option
/// (`_meta['agy.security.warning']`).
@immutable
final class AcpPermissionSecurityWarning {
  /// Creates a security warning.
  const AcpPermissionSecurityWarning({this.title, this.message});

  /// Maximum character count before appending `...`.
  static const maxDisplayLength = 512;

  /// Extracts `_meta['agy.security.warning']`, returning `null` when absent
  /// or empty.
  static AcpPermissionSecurityWarning? tryFromMeta(AcpJsonMap meta) {
    final raw = AcpJson.objectField(meta, 'agy.security.warning');
    if (raw == null) return null;
    final title = _truncateWarning(AcpJson.string(raw, 'title'));
    final message = _truncateWarning(AcpJson.string(raw, 'message'));
    if (title == null && message == null) return null;
    return AcpPermissionSecurityWarning(title: title, message: message);
  }

  static String? _truncateWarning(String? value) {
    final trimmed = value?.trim();
    if (trimmed == null || trimmed.isEmpty) return null;
    if (trimmed.length <= maxDisplayLength) return trimmed;
    var end = maxDisplayLength;
    if ((trimmed.codeUnitAt(end - 1) & 0xFC00) == 0xD800) {
      end--;
    }
    return '${trimmed.substring(0, end)}...';
  }

  /// Optional warning title (truncated safely).
  final String? title;

  /// Optional warning message (truncated safely).
  final String? message;

  /// Preferred user-facing warning text (`message`, falling back to `title`).
  String get displayText => message ?? title ?? '';

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpPermissionSecurityWarning &&
          title == other.title &&
          message == other.message;

  @override
  int get hashCode => Object.hash(title, message);
}

/// A user-selectable answer to a permission request.
final class AcpPermissionOption implements AcpExtensible {
  /// Creates a permission option.
  const AcpPermissionOption({
    required this.id,
    required this.name,
    required this.kind,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a permission option.
  factory AcpPermissionOption.fromJson(AcpJsonMap json) => AcpPermissionOption(
    id: AcpJson.identifier(json, 'optionId') ?? '',
    name: AcpJson.string(json, 'name') ?? '',
    kind: AcpPermissionOptionKind(
      AcpJson.string(json, 'kind') ?? 'reject_once',
    ),
    meta: AcpJson.meta(json),
    extensions: AcpJson.extensions(json, const ['optionId', 'name', 'kind']),
  );

  /// Option identifier.
  final String id;

  /// Display name.
  final String name;

  /// Permission behavior.
  final AcpPermissionOptionKind kind;

  /// Optional provider security warning (`_meta['agy.security.warning']`).
  AcpPermissionSecurityWarning? get securityWarning =>
      AcpPermissionSecurityWarning.tryFromMeta(meta);

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// Subject of an ACP v2 `session/request_permission` request.
sealed class AcpPermissionSubject implements AcpExtensible {
  const AcpPermissionSubject();

  /// Parses a v2 permission subject (`tool_call`, `command`, or open `other`).
  factory AcpPermissionSubject.fromJson(AcpJsonMap json) =>
      switch (AcpJson.string(json, 'type')) {
        'tool_call' => AcpToolCallPermissionSubject.fromJson(json),
        'command' => AcpCommandPermissionSubject.fromJson(json),
        _ => AcpOtherPermissionSubject.fromJson(json),
      };

  /// Subject discriminator.
  String get type;
}

/// Permission subject targeting a tool call (`type: "tool_call"`).
final class AcpToolCallPermissionSubject extends AcpPermissionSubject {
  /// Creates a tool-call permission subject.
  const AcpToolCallPermissionSubject({
    required this.toolCall,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a `tool_call` permission subject.
  factory AcpToolCallPermissionSubject.fromJson(AcpJsonMap json) {
    final rawToolCall =
        AcpJson.objectField(json, 'toolCall') ??
        const <String, Object?>{'toolCallId': ''};
    return AcpToolCallPermissionSubject(
      toolCall: AcpToolCallUpdate.fromJson(rawToolCall),
      meta: AcpJson.meta(json),
      extensions: AcpJson.extensions(json, const ['type', 'toolCall']),
    );
  }

  @override
  String get type => 'tool_call';

  /// Tool call state associated with this permission prompt.
  final AcpToolCallUpdate toolCall;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// Permission subject targeting a shell command (`type: "command"`).
final class AcpCommandPermissionSubject extends AcpPermissionSubject {
  /// Creates a command permission subject.
  const AcpCommandPermissionSubject({
    required this.command,
    required this.cwd,
    this.toolCallId,
    this.terminalId,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a `command` permission subject.
  factory AcpCommandPermissionSubject.fromJson(AcpJsonMap json) =>
      AcpCommandPermissionSubject(
        command: AcpJson.string(json, 'command') ?? '',
        cwd: AcpJson.string(json, 'cwd') ?? '',
        toolCallId: AcpJson.identifier(json, 'toolCallId'),
        terminalId: AcpJson.identifier(json, 'terminalId'),
        meta: AcpJson.meta(json),
        extensions: AcpJson.extensions(json, const [
          'type',
          'command',
          'cwd',
          'toolCallId',
          'terminalId',
        ]),
      );

  @override
  String get type => 'command';

  /// Command line requesting execution (never logged).
  final String command;

  /// Absolute working directory (never logged).
  final String cwd;

  /// Optional associated tool call identifier.
  final String? toolCallId;

  /// Optional associated terminal identifier.
  final String? terminalId;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// Forward-compatible fallback subject for unrecognized v2 permission subjects.
final class AcpOtherPermissionSubject extends AcpPermissionSubject {
  /// Creates an unrecognized permission subject.
  const AcpOtherPermissionSubject({
    required this.type,
    required this.raw,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses an unrecognized permission subject.
  factory AcpOtherPermissionSubject.fromJson(AcpJsonMap json) =>
      AcpOtherPermissionSubject(
        type: AcpJson.string(json, 'type') ?? 'other',
        raw: AcpJson.immutableObject(json),
        meta: AcpJson.meta(json),
        extensions: AcpJson.extensions(json, const ['type']),
      );

  @override
  final String type;

  /// Complete unrecognized subject object.
  final AcpJsonMap raw;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// Parameters of `session/request_permission` (v1 `toolCall` or v2 `title` /
/// `description` / `subject`).
final class AcpPermissionRequest implements AcpExtensible {
  /// Creates permission-request parameters.
  const AcpPermissionRequest({
    required this.sessionId,
    required this.toolCall,
    this.options = const <AcpPermissionOption>[],
    this.isV2 = false,
    this.title,
    this.description,
    this.subject,
    this.hasAmbiguousOrUnsafeShape = false,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses permission-request parameters, distinguishing v1 (`toolCall`) from
  /// v2 (`title` without top-level `toolCall`).
  factory AcpPermissionRequest.fromJson(AcpJsonMap json) {
    final sessionId = AcpJson.identifier(json, 'sessionId') ?? '';
    final options = AcpJson.objectList(
      json['options'],
      AcpPermissionOption.fromJson,
    );
    final rawV1ToolCall = AcpJson.objectField(json, 'toolCall');
    final isV2 = rawV1ToolCall == null && json.containsKey('title');
    final ambiguousOrUnsafe = _permissionRequestHasAmbiguousOrUnsafeShape(
      json,
      isV2: isV2,
    );
    if (isV2) {
      final title = AcpJson.string(json, 'title');
      final description = AcpJson.string(json, 'description');
      final rawSubject = AcpJson.objectField(json, 'subject');
      final subject = rawSubject == null
          ? null
          : AcpPermissionSubject.fromJson(rawSubject);
      final toolCall = switch (subject) {
        AcpToolCallPermissionSubject(:final toolCall) => toolCall,
        AcpCommandPermissionSubject(
          :final command,
          :final cwd,
          :final toolCallId,
        ) =>
          AcpToolCallUpdate(
            toolCallId: toolCallId ?? '',
            title: title,
            reason: description,
            toolKind: AcpToolKind.execute,
            rawInput: <String, Object?>{'command': command, 'cwd': cwd},
          ),
        _ => AcpToolCallUpdate(
          toolCallId: '',
          title: title,
          reason: description,
        ),
      };
      return AcpPermissionRequest(
        sessionId: sessionId,
        toolCall: toolCall,
        options: options,
        isV2: true,
        title: title,
        description: description,
        subject: subject,
        hasAmbiguousOrUnsafeShape: ambiguousOrUnsafe,
        meta: AcpJson.meta(json),
        extensions: AcpJson.extensions(json, const [
          'sessionId',
          'title',
          'description',
          'subject',
          'options',
        ]),
      );
    }
    final toolCall = rawV1ToolCall ?? const <String, Object?>{'toolCallId': ''};
    return AcpPermissionRequest(
      sessionId: sessionId,
      toolCall: AcpToolCallUpdate.fromJson(toolCall),
      options: options,
      hasAmbiguousOrUnsafeShape: ambiguousOrUnsafe,
      meta: AcpJson.meta(json),
      extensions: AcpJson.extensions(json, const [
        'sessionId',
        'toolCall',
        'options',
      ]),
    );
  }

  static bool _permissionRequestHasAmbiguousOrUnsafeShape(
    AcpJsonMap json, {
    required bool isV2,
  }) {
    final rawToolCallField = json['toolCall'];
    final rawSubjectField = json['subject'];
    if (rawToolCallField != null && rawToolCallField is! Map) return true;
    if (rawSubjectField != null && rawSubjectField is! Map) return true;

    final rawV1ToolCall = AcpJson.objectField(json, 'toolCall');
    final rawSubject = AcpJson.objectField(json, 'subject');
    final rawSubjectToolCallField = rawSubject?['toolCall'];
    if (rawSubjectToolCallField != null && rawSubjectToolCallField is! Map) {
      return true;
    }
    final rawSubjectToolCall = rawSubject == null
        ? null
        : AcpJson.objectField(rawSubject, 'toolCall');

    String? canonicalId;
    bool inspectToolCallId(AcpJsonMap? obj) {
      if (obj == null || !obj.containsKey('toolCallId')) return true;
      final raw = obj['toolCallId'];
      if (raw == null) return true;
      if (raw is! String) return false;
      final trimmed = raw.trim();
      if (trimmed.isEmpty) return true;
      if (canonicalId == null) {
        canonicalId = trimmed;
        return true;
      }
      return canonicalId == trimmed;
    }

    if (!inspectToolCallId(rawV1ToolCall) ||
        !inspectToolCallId(rawSubject) ||
        !inspectToolCallId(rawSubjectToolCall)) {
      return true;
    }

    if (rawSubject != null) {
      final rawType = rawSubject['type'];
      if (rawType != null && rawType is! String) return true;
      final subjectType = (rawType as String?)?.trim().toLowerCase() ?? '';
      if (!isV2) {
        if (subjectType != 'tool_call') return true;
        if (rawSubjectToolCall != null) {
          final v1Kind = AcpJson.string(
            rawV1ToolCall ?? const {},
            'kind',
          )?.trim().toLowerCase();
          final subjKind = AcpJson.string(
            rawSubjectToolCall,
            'kind',
          )?.trim().toLowerCase();
          if (v1Kind != null &&
              v1Kind.isNotEmpty &&
              subjKind != null &&
              subjKind.isNotEmpty &&
              v1Kind != subjKind) {
            return true;
          }
          final subjParsed = AcpToolCallUpdate.fromJson(rawSubjectToolCall);
          if (subjParsed.toolKind != null &&
              subjParsed.toolKind != AcpToolKind.read &&
              subjParsed.toolKind != AcpToolKind.search &&
              subjParsed.toolKind != AcpToolKind.think) {
            return true;
          }
          final subjContent = subjParsed.content;
          if (subjContent != null &&
              subjContent.any(
                (item) =>
                    item is! AcpToolContentBlock && item is! AcpToolTerminal,
              )) {
            return true;
          }
        }
      }
    }
    return false;
  }

  /// Session requesting permission.
  final String sessionId;

  /// Tool call awaiting permission (for v2 `tool_call` subjects this is the
  /// subject's tool call without overwriting its title with prompt copy; for
  /// v2 `command`/generic subjects this provides a compatible view).
  final AcpToolCallUpdate toolCall;

  /// Choices offered to the user.
  final List<AcpPermissionOption> options;

  /// Whether this request used the ACP v2 `title`/`subject` shape.
  final bool isV2;

  /// Prompt-only title on ACP v2 permission requests.
  final String? title;

  /// Whether the raw JSON payload carried mixed/conflicting v1 and v2 fields,
  /// malformed identifiers, or a non-`tool_call` `subject` on a non-v2 frame
  /// that must fail closed under policy enforcement.
  final bool hasAmbiguousOrUnsafeShape;

  /// Optional prompt-only description on ACP v2 permission requests.
  final String? description;

  /// Structured subject on ACP v2 permission requests, or `null` when omitted.
  final AcpPermissionSubject? subject;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// Outcome returned for an ACP permission request.
sealed class AcpPermissionOutcome {
  const AcpPermissionOutcome();

  /// Encodes this outcome.
  AcpJsonMap toJson();
}

/// The user selected a permission option.
final class AcpSelectedPermissionOutcome extends AcpPermissionOutcome {
  /// Creates a selected permission outcome.
  const AcpSelectedPermissionOutcome(this.optionId);

  /// Selected option identifier.
  final String optionId;

  @override
  AcpJsonMap toJson() => <String, Object?>{
    'outcome': 'selected',
    'optionId': optionId,
  };
}

/// The permission request was cancelled before selection.
final class AcpCancelledPermissionOutcome extends AcpPermissionOutcome {
  /// Creates a cancelled permission outcome.
  const AcpCancelledPermissionOutcome();

  @override
  AcpJsonMap toJson() => const <String, Object?>{'outcome': 'cancelled'};
}
