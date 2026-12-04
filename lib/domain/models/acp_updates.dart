import 'acp_content.dart';
import 'acp_json.dart';
import 'acp_protocol.dart';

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
    'tool_call' => AcpToolCallUpdate.fromJson(json, isInitial: true),
    'tool_call_update' => AcpToolCallUpdate.fromJson(json),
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
  /// Decodes a live session notice.
  AcpNoticeUpdate.fromJson(AcpJsonMap json)
    : title = AcpJson.string(json, 'title') ?? '',
      severity = AcpJson.string(json, 'severity') ?? 'info',
      description = AcpJson.string(json, 'description'),
      meta = AcpJson.meta(json),
      extensions = const {};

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
/// field was omitted (leave the stored value), and true with [canFork] false
/// when it was `null` (clear) or an object without `fork`.
final class AcpCursorUpdate extends AcpSessionUpdate {
  /// Creates a cursor update.
  const AcpCursorUpdate({
    required this.cursorId,
    this.anchor,
    this.hasCapabilities = false,
    this.canFork = false,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a cursor update.
  factory AcpCursorUpdate.fromJson(AcpJsonMap json) {
    final anchor = AcpJson.objectField(json, 'anchor');
    final capabilities = AcpJson.objectField(json, 'capabilities');
    final fork = capabilities?['fork'];
    return AcpCursorUpdate(
      cursorId: AcpJson.identifier(json, 'cursorId') ?? '',
      anchor: anchor == null ? null : AcpCursorAnchor.tryFromJson(anchor),
      hasCapabilities: json.containsKey('capabilities'),
      canFork: fork != null && fork != false,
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

  @override
  String get kind => 'cursor_update';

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

/// A file diff attached to a tool call.
final class AcpToolDiff extends AcpToolContent {
  /// Creates a tool diff.
  const AcpToolDiff({
    required this.path,
    required this.newText,
    this.oldText,
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a tool diff.
  factory AcpToolDiff.fromJson(AcpJsonMap json) => AcpToolDiff(
    path: AcpJson.string(json, 'path') ?? '',
    oldText: AcpJson.string(json, 'oldText'),
    newText: AcpJson.string(json, 'newText') ?? '',
    meta: AcpJson.meta(json),
    extensions: AcpJson.extensions(json, const [
      'type',
      'path',
      'oldText',
      'newText',
    ]),
  );

  @override
  String get type => 'diff';

  /// Modified file path.
  final String path;

  /// Previous file text, or `null` for a new file.
  final String? oldText;

  /// New file text.
  final String newText;

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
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

  /// Input discriminator.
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
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses a session information update while preserving explicit `null`.
  factory AcpSessionInfoUpdate.fromJson(AcpJsonMap json) =>
      AcpSessionInfoUpdate(
        title: AcpJson.string(json, 'title'),
        hasTitle: json.containsKey('title'),
        meta: AcpJson.meta(json),
        extensions: AcpJson.extensions(json, const ['sessionUpdate', 'title']),
      );

  @override
  String get kind => 'session_info_update';

  /// New title, or `null` when clearing it.
  final String? title;

  /// Whether the update contained the title field.
  final bool hasTitle;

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

  @override
  final AcpJsonMap meta;

  @override
  final AcpJsonMap extensions;
}

/// Parameters of `session/request_permission`.
final class AcpPermissionRequest implements AcpExtensible {
  /// Creates permission-request parameters.
  const AcpPermissionRequest({
    required this.sessionId,
    required this.toolCall,
    this.options = const <AcpPermissionOption>[],
    this.meta = const <String, Object?>{},
    this.extensions = const <String, Object?>{},
  });

  /// Parses permission-request parameters.
  factory AcpPermissionRequest.fromJson(AcpJsonMap json) {
    final toolCall =
        AcpJson.objectField(json, 'toolCall') ??
        const <String, Object?>{'toolCallId': ''};
    return AcpPermissionRequest(
      sessionId: AcpJson.identifier(json, 'sessionId') ?? '',
      toolCall: AcpToolCallUpdate.fromJson(toolCall),
      options: AcpJson.objectList(
        json['options'],
        AcpPermissionOption.fromJson,
      ),
      meta: AcpJson.meta(json),
      extensions: AcpJson.extensions(json, const [
        'sessionId',
        'toolCall',
        'options',
      ]),
    );
  }

  /// Session requesting permission.
  final String sessionId;

  /// Tool call awaiting permission.
  final AcpToolCallUpdate toolCall;

  /// Choices offered to the user.
  final List<AcpPermissionOption> options;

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
