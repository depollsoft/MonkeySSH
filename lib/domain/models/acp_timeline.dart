import 'dart:convert';
import 'dart:math' as math;

import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';

import '../services/acp_v2_terminal_decoder.dart';
import 'acp_attachment.dart';
import 'acp_content.dart';
import 'acp_cursor_placement.dart';
import 'acp_elicitation_questions.dart';
import 'acp_json.dart';
import 'acp_session_cursors.dart';
import 'acp_tool_meta.dart';
import 'acp_updates.dart';
import 'mcp_ui.dart';
import 'utf16_prefix.dart';

part 'acp_timeline_record.dart';

/// Prefix of synthetic [AcpToolCallEntry.toolCallId]s created for
/// `monkeyssh/mcp_ui/tool_event` notifications that have not yet correlated
/// with an ACP `tool_call`.
const String kAcpSyntheticMcpUiToolCallPrefix = 'mcp-ui-';

/// Maximum UTF-16 code units retained in [AcpToolCallEntry.streamedTerminalOutput]
/// when accumulating incremental `_meta.terminal_output` chunks.
const int kAcpToolStreamedOutputMaxChars = 64 * 1024;

/// Bounds applied to a single session's in-memory [AcpTimeline].
///
/// These limits exist purely to cap memory: a long-running or replayed
/// session must never grow its in-memory timeline without bound. When a limit
/// is reached, the oldest entries are dropped and/or the largest payloads are
/// truncated; [AcpTimeline.overflowed] is set so the UI can show a safe,
/// content-free "earlier history was trimmed" state.
@immutable
final class AcpTimelineLimits {
  /// Creates timeline limits.
  const AcpTimelineLimits({
    this.maxEntries = 2000,
    this.maxEntryBytes = 1024 * 1024,
    this.maxRetainedImageBytes = kAcpAttachmentImageDisplayMaxBytes,
    this.maxRetainedAudioBytes = kAcpAttachmentAudioMaxBytes,
    this.maxRetainedMcpUiBytes = kMcpUiMaxResourceBytes,
    this.maxTotalBytes = 16 * 1024 * 1024,
  }) : assert(maxRetainedImageBytes >= 0),
       assert(maxRetainedAudioBytes >= 0),
       assert(maxRetainedMcpUiBytes >= 0);

  /// Maximum retained timeline entries. Oldest entries are dropped first.
  ///
  /// Every tool call is an entry, so a long chat holds many more than it has
  /// prompts. Each update walks all entries to draw the chat, which keeps this
  /// from being much higher; [maxTotalBytes] bounds the memory.
  final int maxEntries;

  /// Maximum approximate bytes retained for a single entry's content.
  ///
  /// Applies independently of [maxTotalBytes] so one oversized message or
  /// tool payload cannot be retained in full even when the timeline overall
  /// is otherwise small.
  final int maxEntryBytes;

  /// Maximum decoded bytes of inline images protected within one message.
  ///
  /// Image payloads are already bounded by the attachment and decoder safety
  /// ceiling. Keeping that separate budget prevents an ordinary pasted
  /// screenshot from being replaced by a text-only memory marker.
  final int maxRetainedImageBytes;

  /// Maximum decoded bytes of inline audio protected within one message.
  ///
  /// Like [maxRetainedImageBytes], this keeps a playable clip from being
  /// replaced by a memory marker. It is separate from the image budget so a
  /// prompt with a screenshot and a voice clip can retain both.
  final int maxRetainedAudioBytes;

  /// Maximum approximate bytes of MCP UI HTML resources protected within a
  /// single tool call or message entry before ordinary entry truncation runs.
  final int maxRetainedMcpUiBytes;

  /// Maximum approximate total bytes retained across the whole timeline.
  final int maxTotalBytes;
}

/// Identifier prefix of prompts this client appends before the agent echoes
/// them.
const _localUserMessageIdPrefix = 'monkeyssh-user-';

/// MonkeyMux's recordPromptTranscriptLocked assigns this prefix until the
/// provider acknowledges a prompt sent without a message ID.
const _bridgeInputIdPrefix = 'monkeymux-input-';

/// Text length of [content] plus one for each block that is not text.
int acpContentSize(List<AcpContentBlock> content) {
  var size = 0;
  for (final block in content) {
    size += block is AcpTextContent ? block.text.length : 1;
  }
  return size;
}

/// Role of a streamed ACP message in the domain timeline.
enum AcpMessageRole {
  /// A prompt authored by the user.
  user,

  /// A response authored by the agent.
  agent,

  /// The agent's reasoning or "thinking" output.
  thought,
}

/// One entry in the normalized domain timeline for a single ACP session.
///
/// Timeline entries are an in-memory, presentation-independent normalization
/// of streamed ACP updates. They deliberately expose raw content blocks and
/// tool data so a later presentation layer can map them, but they are never
/// written to diagnostics, and saved only in the encrypted copy that
/// `AcpSavedChatStore` keeps on this device.
@immutable
sealed class AcpTimelineEntry {
  const AcpTimelineEntry();

  /// Monotonic index in conversation history, or -1 for a waiting prompt.
  int get order;
}

/// A user, agent, or thought message assembled from one or more streamed
/// content chunks that share a message identifier.
@immutable
final class AcpMessageEntry extends AcpTimelineEntry {
  /// Creates a message entry.
  ///
  /// [content] is defensively copied into an unmodifiable list so a caller can
  /// never mutate this entry after construction.
  AcpMessageEntry({
    required this.role,
    required this.order,
    this.messageId,
    this.parentToolCallId,
    this.queued = false,
    this.isWhole = false,
    this.droppedSize = 0,
    this.startedAt,
    List<AcpContentBlock> content = const <AcpContentBlock>[],
  }) : content = List<AcpContentBlock>.unmodifiable(content);

  /// Message role.
  final AcpMessageRole role;

  @override
  final int order;

  /// Identifier grouping streamed chunks into a single message, when present.
  final String? messageId;

  /// Launching tool call for a nested subagent transcript, when present.
  final String? parentToolCallId;

  /// Whether this local user prompt is waiting behind an active turn.
  final bool queued;

  /// Whether the agent sent the message as a whole, replacing what it had sent
  /// of it before, and not only in chunks.
  final bool isWhole;

  /// When this client sent the prompt, or saw the message's first chunk
  /// arrive live. Null for replayed or loaded history, which carries no time.
  final DateTime? startedAt;

  /// Ordered content blocks accumulated for this message.
  final List<AcpContentBlock> content;

  /// Content dropped from this message to stay within memory limits,
  /// measured like [streamedSize].
  final int droppedSize;

  /// How much content this message has received: its text length plus one
  /// for each other block, including content later dropped to stay within
  /// memory limits. It only grows while the message streams, even once the
  /// oldest content is dropped and the retained size stays flat.
  int get streamedSize => droppedSize + acpContentSize(content);

  /// Whether all of the message is here. A limit on this device can have
  /// dropped a part, or the host left it out of a page of the conversation.
  bool get isInFull =>
      droppedSize == 0 &&
      !content.any(
        (block) => block is AcpTextContent && block.text.contains(_leftOutNote),
      );

  /// Whether this is a prompt this client sent, as opposed to one the agent
  /// echoed or replayed.
  bool get isLocalPrompt =>
      role == AcpMessageRole.user &&
      (messageId?.startsWith(_localUserMessageIdPrefix) ?? false);

  /// Returns a copy with [block] appended to [content].
  ///
  /// When the last block and [block] are both text with the same annotations,
  /// meta and extensions, and their combined length stays within
  /// [maxCoalescedTextChars], the text is merged into the last block instead.
  /// A message streamed in thousands of chunks then holds a handful of blocks
  /// rather than one per chunk, keeping every later append, byte estimate,
  /// equality check and Markdown join proportional to that small count.
  AcpMessageEntry appendContent(
    AcpContentBlock block, {
    int maxCoalescedTextChars = 0,
  }) {
    final last = content.lastOrNull;
    final merged =
        last is AcpTextContent &&
            block is AcpTextContent &&
            last.text.length + block.text.length <= maxCoalescedTextChars &&
            _sameTextShape(last, block)
        ? AcpTextContent(
            last.text + block.text,
            annotations: last.annotations,
            meta: last.meta,
            extensions: last.extensions,
          )
        : null;
    if (merged != null && last is AcpTextContent && block is AcpTextContent) {
      // Seed the merged block's cached byte count in O(1) from the previous
      // block + delta so streaming thousands of chunks never rescans the
      // growing string. Skip when a split UTF-16 surrogate pair straddles the
      // join boundary so the fallback recomputes exact UTF-8 bytes.
      final straddlesSurrogate =
          last.text.isNotEmpty &&
          block.text.isNotEmpty &&
          (last.text.codeUnitAt(last.text.length - 1) & 0xFC00) == 0xD800;
      if (!straddlesSurrogate) {
        final prevBytes = _contentBlockByteCache[last];
        if (prevBytes != null) {
          _contentBlockByteCache[merged] =
              prevBytes + (_jsonStringUtf8ByteLength(block.text) - 2);
        }
      }
    }
    return AcpMessageEntry(
      role: role,
      order: order,
      messageId: messageId,
      parentToolCallId: parentToolCallId,
      queued: queued,
      isWhole: isWhole,
      droppedSize: droppedSize,
      startedAt: startedAt,
      content: merged == null
          ? [...content, block]
          : [...content.sublist(0, content.length - 1), merged],
    );
  }

  /// This message as it went on in [later], the same one from another
  /// timeline.
  ///
  /// A timeline that has dropped a message begins it again with the next
  /// chunk, so [later] can be only a part, which may repeat some of this one.
  /// The result has [order], or that of [later].
  AcpMessageEntry continuedBy(AcpMessageEntry later, {int? order}) {
    var repeated = later.isWhole
        ? null
        : _repeatedLength(_textOf(content), _textOf(later.content));
    if (repeated == null) return later._at(order ?? later.order);
    final joined = [...content];
    for (final block in later.content) {
      if (block is! AcpTextContent) {
        if (!content.contains(block)) joined.add(block);
      } else if (repeated! >= block.text.length) {
        repeated -= block.text.length;
      } else {
        joined.add(
          repeated == 0
              ? block
              : AcpTextContent(
                  block.text.substring(repeated),
                  annotations: block.annotations,
                  meta: block.meta,
                  extensions: block.extensions,
                ),
        );
        repeated = 0;
      }
    }
    return AcpMessageEntry(
      role: later.role,
      order: order ?? later.order,
      messageId: later.messageId,
      parentToolCallId: later.parentToolCallId,
      queued: later.queued,
      isWhole: isWhole,
      droppedSize: droppedSize,
      startedAt: later.startedAt,
      content: joined,
    );
  }

  AcpMessageEntry _at(int order) => order == this.order
      ? this
      : AcpMessageEntry(
          role: role,
          order: order,
          messageId: messageId,
          parentToolCallId: parentToolCallId,
          queued: queued,
          isWhole: isWhole,
          droppedSize: droppedSize,
          startedAt: startedAt,
          content: content,
        );

  static String _textOf(List<AcpContentBlock> content) =>
      content.whereType<AcpTextContent>().map((block) => block.text).join();

  static bool _sameTextShape(AcpTextContent a, AcpTextContent b) {
    if (identical(a.meta, b.meta) &&
        identical(a.extensions, b.extensions) &&
        identical(a.annotations, b.annotations)) {
      return true;
    }
    const equality = DeepCollectionEquality();
    return (identical(a.meta, b.meta) || equality.equals(a.meta, b.meta)) &&
        (identical(a.extensions, b.extensions) ||
            equality.equals(a.extensions, b.extensions)) &&
        (identical(a.annotations, b.annotations) ||
            equality.equals(a.annotations?.toJson(), b.annotations?.toJson()));
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpMessageEntry &&
          role == other.role &&
          order == other.order &&
          messageId == other.messageId &&
          parentToolCallId == other.parentToolCallId &&
          queued == other.queued &&
          isWhole == other.isWhole &&
          droppedSize == other.droppedSize &&
          startedAt == other.startedAt &&
          const ListEquality<AcpContentBlock>().equals(content, other.content);

  @override
  int get hashCode => Object.hash(
    role,
    order,
    messageId,
    parentToolCallId,
    queued,
    isWhole,
    droppedSize,
    startedAt,
    const ListEquality<AcpContentBlock>().hash(content),
  );
}

/// Fewer characters than this can be in two texts by chance.
const _certainRepeat = 16;

/// How much of the start of [later] is in [earlier] already, when both are
/// from one text that only grows, or `null` when [later] has all of it.
///
/// Only when it [isLong] can [later] be from the middle of [earlier].
int? _repeatedLength(String earlier, String later, {bool? isLong}) {
  if (later.contains(earlier)) return null;
  if (earlier.startsWith(later) ||
      (isLong ?? later.length >= _certainRepeat) && earlier.contains(later)) {
    return later.length;
  }
  return _overlap(earlier.codeUnits, later.codeUnits);
}

/// The length of the longest end of [earlier] that [later] starts with.
int _overlap<T>(List<T> earlier, List<T> later) {
  // Knuth-Morris-Pratt: a text that repeats itself takes no longer.
  final borders = Int32List(later.length);
  for (var i = 1, length = 0; i < later.length; i++) {
    while (length > 0 && later[i] != later[length]) {
      length = borders[length - 1];
    }
    if (later[i] == later[length]) length++;
    borders[i] = length;
  }
  var length = 0;
  for (
    var i = math.max(0, earlier.length - later.length);
    i < earlier.length && later.isNotEmpty;
    i++
  ) {
    while (length > 0 && earlier[i] != later[length]) {
      length = borders[length - 1];
    }
    if (earlier[i] == later[length]) length++;
  }
  return length;
}

/// Raster image file extensions recognized for tool `resource_link` previews.
const _toolImageResourceExtensions = <String>{
  '.png',
  '.jpg',
  '.jpeg',
  '.gif',
  '.webp',
  '.bmp',
};

final _toolImageSchemePattern = RegExp('^[A-Za-z][A-Za-z0-9+.-]*:');
final _toolImageWindowsDrivePattern = RegExp(r'^[A-Za-z]:[/\\]');

bool _looksLikeToolImageResourceLink({required String uri, String? mimeType}) {
  final normalizedMime = mimeType?.split(';').first.trim().toLowerCase();
  if (normalizedMime != null && normalizedMime.isNotEmpty) {
    if (!normalizedMime.startsWith('image/') ||
        normalizedMime == 'image/svg+xml') {
      return false;
    }
  }
  var path = uri.trim();
  if (path.isEmpty || path.startsWith('//') || path.startsWith(r'\\')) {
    return false;
  }
  if (path.length >= 5 && path.substring(0, 5).toLowerCase() == 'file:') {
    final parsed = Uri.tryParse(path);
    if (parsed == null || parsed.scheme.toLowerCase() != 'file') {
      return false;
    }
    if (parsed.host.isNotEmpty && parsed.host.toLowerCase() != 'localhost') {
      return false;
    }
    try {
      path = Uri.decodeComponent(parsed.path);
    } on FormatException {
      return false;
    }
    if (!path.startsWith('/') || path.startsWith('//') || path == '/') {
      return false;
    }
  } else if (!path.startsWith('/') &&
      !_toolImageWindowsDrivePattern.hasMatch(path) &&
      (_toolImageSchemePattern.hasMatch(path) ||
          path == '~' ||
          path.startsWith('~/') ||
          path.startsWith(r'~\'))) {
    return false;
  }
  if (normalizedMime != null && normalizedMime.isNotEmpty) {
    return true;
  }
  final lastSlash = math.max(path.lastIndexOf('/'), path.lastIndexOf(r'\'));
  final lastDot = path.lastIndexOf('.');
  if (lastDot <= lastSlash) return false;
  return _toolImageResourceExtensions.contains(
    path.substring(lastDot).toLowerCase(),
  );
}

typedef _AcpToolImageState = ({int embedded, int links, bool restricted});

const _AcpToolImageState _emptyToolImageState = (
  embedded: 0,
  links: 0,
  restricted: false,
);

int _clampToolImageCount(int count) => count > 2 ? 2 : count;

_AcpToolImageState _toolImageStateFromResults(
  AcpToolImageResults results,
) => switch (results) {
  AcpToolImageResults.none => _emptyToolImageState,
  AcpToolImageResults.single => (embedded: 1, links: 0, restricted: false),
  AcpToolImageResults.multiple => (embedded: 2, links: 0, restricted: false),
  AcpToolImageResults.restricted => (embedded: 0, links: 0, restricted: true),
};

_AcpToolImageState _appendToolImageState(
  _AcpToolImageState current,
  AcpToolContent item,
) {
  if (current.restricted) return current;
  if (item case AcpToolContentBlock(
    content: AcpImageContent(:final annotations),
  )) {
    final audience = annotations?.audience;
    if (audience != null && audience.isNotEmpty && !audience.contains('user')) {
      return (embedded: 0, links: 0, restricted: true);
    }
    return (
      embedded: _clampToolImageCount(current.embedded + 1),
      links: current.links,
      restricted: false,
    );
  }
  if (item case AcpToolContentBlock(
    content: AcpResourceLinkContent(
      :final uri,
      :final mimeType,
      :final annotations,
    ),
  )) {
    final audience = annotations?.audience;
    if (audience != null && audience.isNotEmpty && !audience.contains('user')) {
      return (embedded: 0, links: 0, restricted: true);
    }
    if (_looksLikeToolImageResourceLink(uri: uri, mimeType: mimeType)) {
      return (
        embedded: current.embedded,
        links: _clampToolImageCount(current.links + 1),
        restricted: false,
      );
    }
  }
  return current;
}

bool _rawOutputHasRestrictedMedia(Object? rawOutput) {
  const maxNodes = 256;
  var visited = 0;
  bool visit(Object? value, int depth) {
    if (visited++ >= maxNodes || value == null || depth > 6) return false;
    if (value is Map) {
      final rawType = value['type'];
      if (rawType is String) {
        final lower = rawType.toLowerCase();
        if (lower == 'image' || lower == 'resource_link') {
          if (value['annotations'] case {'audience': final List audience}
              when audience.isNotEmpty && !audience.contains('user')) {
            return true;
          }
          return false;
        }
      }
      for (final entry in value.entries) {
        if (visited >= maxNodes) return false;
        if (visit(entry.value, depth + 1)) return true;
      }
      return false;
    }
    if (value is Iterable) {
      for (final child in value) {
        if (visited >= maxNodes) return false;
        if (visit(child, depth + 1)) return true;
      }
    }
    return false;
  }

  return visit(rawOutput, 0);
}

_AcpToolImageState _toolImageStateFromContent(List<AcpToolContent> content) {
  var state = _emptyToolImageState;
  for (final item in content) {
    state = _appendToolImageState(state, item);
  }
  return state;
}

AcpToolImageResults _toolImageResultsFromState(_AcpToolImageState state) {
  if (state.restricted) return AcpToolImageResults.restricted;
  final count = math.max(state.embedded, state.links);
  return switch (count) {
    0 => AcpToolImageResults.none,
    1 => AcpToolImageResults.single,
    _ => AcpToolImageResults.multiple,
  };
}

/// Image results reported in typed tool content, before history drops bytes.
enum AcpToolImageResults {
  /// No image was reported in typed content.
  none,

  /// Exactly one image was reported and it is visible to the user.
  single,

  /// Multiple visible images cannot be paired with a single read location.
  multiple,

  /// At least one image excludes the user. Raw duplicates have no reliable audience.
  restricted,
}

/// A single tool call assembled by merging its initial `tool_call` update with
/// every later `tool_call_update` that shares the same tool-call identifier.
@immutable
final class AcpToolCallEntry extends AcpTimelineEntry {
  /// Creates a tool-call entry.
  factory AcpToolCallEntry({
    required String toolCallId,
    required int order,
    String? title,
    String? name,
    String? reason,
    AcpToolKind? toolKind,
    AcpToolStatus? status,
    List<AcpToolContent> content = const <AcpToolContent>[],
    bool hasWholeContent = false,
    bool contentTruncated = false,
    bool hasUnlistedDiffs = false,
    AcpToolImageResults? imageResults,
    List<AcpToolLocation> locations = const <AcpToolLocation>[],
    Object? rawInput,
    Object? rawOutput,
    bool canCancel = false,
    String? parentToolCallId,
    bool isSubagent = false,
    AcpJsonMap meta = const <String, Object?>{},
    List<McpUiAttachment> mcpUiAttachments = const <McpUiAttachment>[],
    DateTime? startedAt,
    DateTime? updatedAt,
    DateTime? completedAt,
    int streamUpdateCount = 0,
    String? streamedTerminalOutput,
    bool streamedTerminalOutputTruncated = false,
    String? streamedTerminalId,
    String? streamedTerminalCwd,
    int? streamedTerminalExitCode,
    String? streamedTerminalSignal,
  }) => AcpToolCallEntry._(
    toolCallId: toolCallId,
    order: order,
    title: title,
    name: name,
    reason: reason,
    toolKind: toolKind,
    status: status,
    content: content,
    hasWholeContent: hasWholeContent,
    contentTruncated: contentTruncated,
    hasUnlistedDiffs: hasUnlistedDiffs,
    imageState: imageResults == null
        ? _toolImageStateFromContent(content)
        : _toolImageStateFromResults(imageResults),
    locations: locations,
    rawInput: rawInput,
    rawOutput: rawOutput,
    canCancel: canCancel,
    hasCapabilities: canCancel,
    parentToolCallId: parentToolCallId,
    isSubagent: isSubagent,
    meta: meta,
    mcpUiAttachments: mcpUiAttachments,
    startedAt: startedAt,
    updatedAt: updatedAt,
    completedAt: completedAt,
    streamUpdateCount: streamUpdateCount,
    streamedTerminalOutput: streamedTerminalOutput,
    streamedTerminalOutputTruncated: streamedTerminalOutputTruncated,
    streamedTerminalId: streamedTerminalId,
    streamedTerminalCwd: streamedTerminalCwd,
    streamedTerminalExitCode: streamedTerminalExitCode,
    streamedTerminalSignal: streamedTerminalSignal,
  );

  AcpToolCallEntry._({
    required this.toolCallId,
    required this.order,
    required _AcpToolImageState imageState,
    this.title,
    this.name,
    this.reason,
    this.toolKind,
    this.status,
    List<AcpToolContent> content = const <AcpToolContent>[],
    this.hasWholeContent = false,
    this.contentTruncated = false,
    this.hasUnlistedDiffs = false,
    List<AcpToolLocation> locations = const <AcpToolLocation>[],
    this.rawInput,
    this.rawOutput,
    this.canCancel = false,
    this.hasCapabilities = false,
    this.parentToolCallId,
    this.isSubagent = false,
    AcpJsonMap meta = const <String, Object?>{},
    List<McpUiAttachment> mcpUiAttachments = const <McpUiAttachment>[],
    this.startedAt,
    this.updatedAt,
    this.completedAt,
    this.streamUpdateCount = 0,
    this.streamedTerminalOutput,
    this.streamedTerminalOutputTruncated = false,
    this.streamedTerminalId,
    this.streamedTerminalCwd,
    this.streamedTerminalExitCode,
    this.streamedTerminalSignal,
  }) : content = List<AcpToolContent>.unmodifiable(content),
       _imageState = imageState,
       locations = List<AcpToolLocation>.unmodifiable(locations),
       meta = meta.isEmpty
           ? const <String, Object?>{}
           : AcpJson.immutableObject(meta),
       mcpUiAttachments = List<McpUiAttachment>.unmodifiable(mcpUiAttachments);

  /// Tool-call identifier.
  final String toolCallId;

  @override
  final int order;

  /// Latest known title.
  final String? title;

  /// Latest known machine-readable tool name, such as `Bash`.
  final String? name;

  /// Latest known host-provided human-readable reason or intent (never logged).
  final String? reason;

  /// Latest known tool kind.
  final AcpToolKind? toolKind;

  /// Latest known status.
  final AcpToolStatus? status;

  /// Latest known content payloads.
  final List<AcpToolContent> content;

  /// Whether [content] has been here since the call began or the agent last
  /// replaced it, so that nothing goes before it.
  final bool hasWholeContent;

  /// True when retention discarded whole content blocks. A remaining
  /// text block may then describe only part of an omitted edit.
  final bool contentTruncated;

  /// True if even the path or summary of an edit did not fit. Keep this
  /// independent of the byte budget so the card can still warn the user.
  final bool hasUnlistedDiffs;

  final _AcpToolImageState _imageState;

  /// Count and visibility of image results, retained even when [content] is trimmed.
  AcpToolImageResults get imageResults =>
      _toolImageResultsFromState(_imageState);

  /// Latest known associated file locations.
  final List<AcpToolLocation> locations;

  /// Latest opaque raw input.
  final Object? rawInput;

  /// Latest opaque raw output.
  final Object? rawOutput;

  /// Whether the agent allows cancelling this tool call via `tool_call/cancel`
  /// (ACP v2 `capabilities.cancel`).
  final bool canCancel;

  /// Whether any update said what [canCancel] is. Without one an earlier copy
  /// of the tool call can know.
  final bool hasCapabilities;

  /// Launching tool call for a nested subagent update, when present.
  final String? parentToolCallId;

  /// Whether this tool launches a nested subagent transcript.
  final bool isSubagent;

  /// Latest merged `_meta` map carried by ACP tool-call updates (never logged).
  final AcpJsonMap meta;

  /// MCP App / MCP UI attachments discovered on or correlated with this tool
  /// call.
  final List<McpUiAttachment> mcpUiAttachments;

  /// When this tool call was first observed active live, or `null` for
  /// replayed history or single-frame already-terminal updates.
  final DateTime? startedAt;

  /// When this tool call last received a live update, or `null` for replay.
  final DateTime? updatedAt;

  /// When this tool call transitioned to a terminal state live, or `null`
  /// while active or for replayed history.
  final DateTime? completedAt;

  /// Monotonic count of merged updates observed for this tool call.
  final int streamUpdateCount;

  /// Bounded tail of incremental `_meta.terminal_output` chunks streamed by
  /// adapters that support the `terminal_output` capability (never logged).
  final String? streamedTerminalOutput;

  /// Whether earlier characters were dropped from [streamedTerminalOutput].
  final bool streamedTerminalOutputTruncated;

  /// Agent-reported terminal identifier from `_meta.terminal_info`,
  /// `_meta.terminal_output`, or `_meta.terminal_exit`.
  final String? streamedTerminalId;

  /// Working directory reported by `_meta.terminal_info` (never logged).
  final String? streamedTerminalCwd;

  /// Exit code reported by `_meta.terminal_exit`.
  final int? streamedTerminalExitCode;

  /// Signal reported by `_meta.terminal_exit`.
  final String? streamedTerminalSignal;

  /// Whether this entry has live streaming output (either accumulated via
  /// `_meta.terminal_output` or bound to a client-managed terminal).
  bool get hasLiveOutput =>
      (streamedTerminalOutput?.isNotEmpty ?? false) ||
      content.any((item) => item is AcpToolTerminal);

  /// Whether this entry was synthesized from an uncorrelated
  /// `monkeyssh/mcp_ui/tool_event` notification.
  bool get isSyntheticMcpUi =>
      toolCallId.startsWith(kAcpSyntheticMcpUiToolCallPrefix);

  /// Returns a copy with the non-null fields of [update] merged in.
  ///
  /// Content, locations, input, and output are treated as complete
  /// replacements per the ACP tool-call-update semantics; unspecified fields
  /// retain their previous value. Incremental `_meta.terminal_output` chunks
  /// are accumulated into [streamedTerminalOutput] rather than overwritten.
  AcpToolCallEntry merge(
    AcpToolCallUpdate update, {
    String? child,
    DateTime? timestamp,
  }) {
    final nextTitle = update.title ?? title;
    final nextName = update.name ?? name;
    final nextReason = update.reason ?? reason;
    final nextStatus = update.status ?? status;
    final nextContent = update.content == null
        ? content
        : List<AcpToolContent>.unmodifiable(update.content!);
    final nextLocations = update.locations == null
        ? locations
        : List<AcpToolLocation>.unmodifiable(update.locations!);
    final nextRawInput = update.rawInput ?? rawInput;
    final nextRawOutput = update.rawOutput ?? rawOutput;

    final terminalDelta = _extractTerminalMetaDelta(update.meta);
    var nextStreamedOutput = streamedTerminalOutput;
    var nextStreamedTruncated = streamedTerminalOutputTruncated;
    int? nextStreamedOutputBytes;
    if (terminalDelta.outputChunk case final chunk? when chunk.isNotEmpty) {
      final prevOutput = nextStreamedOutput;
      final prevBytes = prevOutput == null
          ? 0
          : (_streamedOutputByteCache[this] ?? _utf8ByteLength(prevOutput));
      final chunkBytes = _utf8ByteLength(chunk);
      final combined = prevOutput == null ? chunk : '$prevOutput$chunk';
      if (combined.length > kAcpToolStreamedOutputMaxChars) {
        nextStreamedOutput = _tailSubstring(
          combined,
          kAcpToolStreamedOutputMaxChars,
        );
        nextStreamedTruncated = true;
        final droppedChars = combined.length - nextStreamedOutput.length;
        if (droppedChars <= nextStreamedOutput.length) {
          nextStreamedOutputBytes =
              prevBytes +
              chunkBytes -
              _utf8ByteLengthRange(combined, 0, droppedChars);
        }
      } else {
        nextStreamedOutput = combined;
        nextStreamedOutputBytes = prevBytes + chunkBytes;
      }
    } else if (nextStreamedOutput != null) {
      nextStreamedOutputBytes = _streamedOutputByteCache[this];
    }
    final nextStreamedTerminalId =
        terminalDelta.terminalId ?? streamedTerminalId;
    final nextStreamedCwd = terminalDelta.cwd ?? streamedTerminalCwd;
    final nextStreamedExitCode =
        terminalDelta.exitCode ?? streamedTerminalExitCode;
    final nextStreamedSignal = terminalDelta.signal ?? streamedTerminalSignal;

    final nextMeta = _mergeToolMeta(meta, update.meta);

    final isTerminal = _isTerminalToolStatus(nextStatus);
    var nextStartedAt = startedAt;
    var nextUpdatedAt = updatedAt;
    var nextCompletedAt = completedAt;
    if (timestamp != null) {
      nextUpdatedAt = timestamp;
      if (nextStartedAt == null) {
        if (!isTerminal) {
          nextStartedAt = timestamp;
        }
      } else if (isTerminal && nextCompletedAt == null) {
        nextCompletedAt = timestamp;
      }
    }

    final isCancelled =
        nextStatus == AcpToolStatus.cancelled ||
        nextStatus == AcpToolStatus.failed;
    final extracted = extractMcpUiAttachmentsFromToolCall(
      toolCallId: toolCallId,
      title: nextTitle,
      name: nextName,
      meta: nextMeta,
      content: nextContent,
      rawInput: nextRawInput,
      rawOutput: nextRawOutput,
      isCancelled: isCancelled,
    );
    final mergedAttachments = _mergeToolCallAttachments(
      existing: mcpUiAttachments,
      incoming: extracted,
      toolInput: AcpJson.object(nextRawInput),
      toolResult: extractMcpCallToolResult(
        rawOutput: nextRawOutput,
        content: nextContent,
      ),
      isCancelled: isCancelled,
    );
    final mergedEntry = AcpToolCallEntry._(
      toolCallId: toolCallId,
      order: order,
      title: nextTitle,
      name: nextName,
      reason: nextReason,
      toolKind: update.toolKind ?? toolKind,
      status: nextStatus,
      content: nextContent,
      contentTruncated: update.content == null && contentTruncated,
      hasUnlistedDiffs: update.content == null && hasUnlistedDiffs,
      hasWholeContent:
          hasWholeContent ||
          update.content != null ||
          (update.isInitial && streamUpdateCount == 0),
      locations: nextLocations,
      imageState: update.content == null
          ? _imageState
          : _toolImageStateFromContent(nextContent),
      rawInput: nextRawInput,
      rawOutput: nextRawOutput,
      canCancel: update.hasCapabilities ? update.canCancel : canCancel,
      hasCapabilities: hasCapabilities || update.hasCapabilities,
      parentToolCallId: child == null
          ? (acpMetaParentToolCallId(update.meta) ?? parentToolCallId)
          : acpChildGroup(child),
      isSubagent: isSubagent || acpMetaIsSubagent(update.meta),
      meta: nextMeta,
      mcpUiAttachments: mergedAttachments,
      startedAt: nextStartedAt,
      updatedAt: nextUpdatedAt,
      completedAt: nextCompletedAt,
      streamUpdateCount: streamUpdateCount + 1,
      streamedTerminalOutput: nextStreamedOutput,
      streamedTerminalOutputTruncated: nextStreamedTruncated,
      streamedTerminalId: nextStreamedTerminalId,
      streamedTerminalCwd: nextStreamedCwd,
      streamedTerminalExitCode: nextStreamedExitCode,
      streamedTerminalSignal: nextStreamedSignal,
    );
    if (nextStreamedOutputBytes != null) {
      _streamedOutputByteCache[mergedEntry] = nextStreamedOutputBytes;
    }
    return mergedEntry;
  }

  /// Returns a copy with [item] appended to [content] (ACP v2
  /// `tool_call_content_chunk`).
  AcpToolCallEntry appendToolContent(
    AcpToolContent item, {
    DateTime? timestamp,
  }) => AcpToolCallEntry._(
    toolCallId: toolCallId,
    order: order,
    title: title,
    name: name,
    reason: reason,
    toolKind: toolKind,
    status: status,
    content: [...content, item],
    hasWholeContent: hasWholeContent,
    contentTruncated: contentTruncated,
    hasUnlistedDiffs: hasUnlistedDiffs,
    imageState: _appendToolImageState(_imageState, item),
    locations: locations,
    rawInput: rawInput,
    rawOutput: rawOutput,
    canCancel: canCancel,
    hasCapabilities: hasCapabilities,
    parentToolCallId: parentToolCallId,
    isSubagent: isSubagent,
    meta: meta,
    mcpUiAttachments: mcpUiAttachments,
    startedAt: startedAt ?? (!_isTerminalToolStatus(status) ? timestamp : null),
    updatedAt: timestamp ?? updatedAt,
    completedAt: completedAt,
    streamUpdateCount: streamUpdateCount + 1,
    streamedTerminalOutput: streamedTerminalOutput,
    streamedTerminalOutputTruncated: streamedTerminalOutputTruncated,
    streamedTerminalId: streamedTerminalId,
    streamedTerminalCwd: streamedTerminalCwd,
    streamedTerminalExitCode: streamedTerminalExitCode,
    streamedTerminalSignal: streamedTerminalSignal,
  );

  /// This tool call as it went on in [later], the same one from another
  /// timeline.
  ///
  /// A timeline that has dropped a tool call begins it again with the next
  /// update, so [later] can lack what only earlier updates said. The result
  /// has [order], or that of [later].
  AcpToolCallEntry continuedBy(AcpToolCallEntry later, {int? order}) {
    final late =
        content.any(_hasLatePicture) || later.content.any(_hasLatePicture);
    final merged = merge(
      AcpToolCallUpdate(
        toolCallId: toolCallId,
        title: later.title,
        name: later.name,
        reason: later.reason,
        toolKind: later.toolKind,
        status: later.status,
        content: later.hasWholeContent
            ? later.content
            : later.content.isEmpty
            ? null
            : [
                ...content,
                ...later.content.skip(
                  _overlap(
                    _asJson(content, picturesByHash: late),
                    _asJson(later.content, picturesByHash: late),
                  ),
                ),
              ],
        locations: later.locations.isEmpty ? null : later.locations,
        rawInput: later.rawInput,
        rawOutput: later.rawOutput,
        hasCapabilities: later.hasCapabilities,
        canCancel: later.canCancel,
        meta: later.meta,
      ),
    );
    var output = later.streamedTerminalOutput ?? streamedTerminalOutput;
    var outputTruncated = later.streamedTerminalOutput == null
        ? streamedTerminalOutputTruncated
        : later.streamedTerminalOutputTruncated;
    if ((streamedTerminalOutput, later.streamedTerminalOutput) case (
      final earlier?,
      final since?,
    )) {
      if (_repeatedLength(earlier, since) case final repeated?) {
        final joined = '$earlier${since.substring(repeated)}';
        output = _tailSubstring(joined, kAcpToolStreamedOutputMaxChars);
        outputTruncated =
            streamedTerminalOutputTruncated || output.length < joined.length;
      }
    }
    return AcpToolCallEntry._(
      toolCallId: toolCallId,
      order: order ?? later.order,
      title: merged.title,
      name: merged.name,
      reason: merged.reason,
      toolKind: merged.toolKind,
      status: merged.status,
      content: merged.content,
      hasWholeContent: merged.hasWholeContent,
      contentTruncated:
          later.contentTruncated ||
          (!later.hasWholeContent && contentTruncated),
      hasUnlistedDiffs:
          later.hasUnlistedDiffs ||
          (!later.hasWholeContent && hasUnlistedDiffs),
      imageState: later.hasWholeContent
          ? later._imageState
          : merged._imageState,
      locations: merged.locations,
      rawInput: merged.rawInput,
      rawOutput: merged.rawOutput,
      canCancel: merged.canCancel,
      hasCapabilities: merged.hasCapabilities,
      parentToolCallId: later.parentToolCallId ?? merged.parentToolCallId,
      isSubagent: merged.isSubagent || later.isSubagent,
      meta: merged.meta,
      mcpUiAttachments: later.mcpUiAttachments.isEmpty
          ? merged.mcpUiAttachments
          : later.mcpUiAttachments,
      // Without its title it began here later than it did.
      startedAt: later.title == null ? startedAt : later.startedAt,
      updatedAt: later.updatedAt ?? updatedAt,
      completedAt: later.completedAt ?? completedAt,
      streamUpdateCount: streamUpdateCount + later.streamUpdateCount,
      streamedTerminalOutput: output,
      streamedTerminalOutputTruncated: outputTruncated,
      streamedTerminalId: later.streamedTerminalId ?? streamedTerminalId,
      streamedTerminalCwd: later.streamedTerminalCwd ?? streamedTerminalCwd,
      streamedTerminalExitCode:
          later.streamedTerminalExitCode ?? streamedTerminalExitCode,
      streamedTerminalSignal:
          later.streamedTerminalSignal ?? streamedTerminalSignal,
    );
  }

  /// Keeps the block and image metadata when comparing a deferred picture
  /// with an inline copy or a mark from another page.
  static List<String> _asJson(
    List<AcpToolContent> content, {
    required bool picturesByHash,
  }) => [
    for (final item in content)
      jsonEncode(switch (item) {
        AcpToolContentBlock(content: final AcpImageContent image)
            when picturesByHash =>
          _extended(item, {
            'type': item.type,
            'content': image.comparisonJson(),
          }),
        _ => _toolContentToJson(item),
      }),
  ];

  static bool _hasLatePicture(AcpToolContent item) => switch (item) {
    AcpToolContentBlock(content: AcpImageContent(latePicture: _?)) => true,
    _ => false,
  };

  /// Returns a copy synced with an ACP v2 agent-owned display terminal state.
  AcpToolCallEntry withDisplayTerminal(AcpDisplayTerminal terminal) =>
      AcpToolCallEntry._(
        toolCallId: toolCallId,
        order: order,
        title: title,
        name: name,
        reason: reason,
        toolKind: toolKind,
        status: status,
        content: content,
        hasWholeContent: hasWholeContent,
        contentTruncated: contentTruncated,
        hasUnlistedDiffs: hasUnlistedDiffs,
        locations: locations,
        imageState: _imageState,
        rawInput: rawInput,
        rawOutput: rawOutput,
        canCancel: canCancel,
        hasCapabilities: hasCapabilities,
        parentToolCallId: parentToolCallId,
        isSubagent: isSubagent,
        meta: meta,
        mcpUiAttachments: mcpUiAttachments,
        startedAt: startedAt,
        updatedAt: updatedAt,
        completedAt: completedAt,
        streamUpdateCount: streamUpdateCount,
        streamedTerminalOutput: terminal.output.isEmpty
            ? (terminal.outputTruncated ? '' : null)
            : terminal.output,
        streamedTerminalOutputTruncated: terminal.outputTruncated,
        streamedTerminalId: terminal.terminalId,
        streamedTerminalCwd: terminal.cwd ?? streamedTerminalCwd,
        streamedTerminalExitCode:
            terminal.exitStatus?.exitCode ?? streamedTerminalExitCode,
        streamedTerminalSignal:
            terminal.exitStatus?.signal ?? streamedTerminalSignal,
      );

  /// Returns a copy with updated [mcpUiAttachments] and optional status/raw
  /// payload overrides.
  AcpToolCallEntry withMcpUiAttachments(
    List<McpUiAttachment> attachments, {
    AcpToolStatus? status,
    Object? rawInput,
    Object? rawOutput,
  }) => AcpToolCallEntry._(
    toolCallId: toolCallId,
    order: order,
    title: title,
    name: name,
    reason: reason,
    toolKind: toolKind,
    status: status ?? this.status,
    content: content,
    hasWholeContent: hasWholeContent,
    contentTruncated: contentTruncated,
    hasUnlistedDiffs: hasUnlistedDiffs,
    locations: locations,
    imageState: _imageState,
    rawInput: rawInput ?? this.rawInput,
    rawOutput: rawOutput ?? this.rawOutput,
    canCancel: canCancel,
    hasCapabilities: hasCapabilities,
    parentToolCallId: parentToolCallId,
    isSubagent: isSubagent,
    meta: meta,
    mcpUiAttachments: attachments,
    startedAt: startedAt,
    updatedAt: updatedAt,
    completedAt: completedAt,
    streamUpdateCount: streamUpdateCount,
    streamedTerminalOutput: streamedTerminalOutput,
    streamedTerminalOutputTruncated: streamedTerminalOutputTruncated,
    streamedTerminalId: streamedTerminalId,
    streamedTerminalCwd: streamedTerminalCwd,
    streamedTerminalExitCode: streamedTerminalExitCode,
    streamedTerminalSignal: streamedTerminalSignal,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpToolCallEntry &&
          toolCallId == other.toolCallId &&
          order == other.order &&
          title == other.title &&
          name == other.name &&
          reason == other.reason &&
          toolKind == other.toolKind &&
          status == other.status &&
          imageResults == other.imageResults &&
          canCancel == other.canCancel &&
          hasCapabilities == other.hasCapabilities &&
          const DeepCollectionEquality().equals(rawInput, other.rawInput) &&
          const DeepCollectionEquality().equals(rawOutput, other.rawOutput) &&
          parentToolCallId == other.parentToolCallId &&
          isSubagent == other.isSubagent &&
          startedAt == other.startedAt &&
          updatedAt == other.updatedAt &&
          completedAt == other.completedAt &&
          streamUpdateCount == other.streamUpdateCount &&
          streamedTerminalOutput == other.streamedTerminalOutput &&
          streamedTerminalOutputTruncated ==
              other.streamedTerminalOutputTruncated &&
          streamedTerminalId == other.streamedTerminalId &&
          streamedTerminalCwd == other.streamedTerminalCwd &&
          streamedTerminalExitCode == other.streamedTerminalExitCode &&
          streamedTerminalSignal == other.streamedTerminalSignal &&
          const DeepCollectionEquality().equals(meta, other.meta) &&
          const ListEquality<McpUiAttachment>().equals(
            mcpUiAttachments,
            other.mcpUiAttachments,
          ) &&
          hasWholeContent == other.hasWholeContent &&
          contentTruncated == other.contentTruncated &&
          hasUnlistedDiffs == other.hasUnlistedDiffs &&
          const ListEquality<AcpToolContent>().equals(content, other.content) &&
          const ListEquality<AcpToolLocation>().equals(
            locations,
            other.locations,
          );

  @override
  int get hashCode => Object.hash(
    toolCallId,
    order,
    title,
    name,
    toolKind,
    status,
    imageResults,
    const DeepCollectionEquality().hash(rawInput),
    const DeepCollectionEquality().hash(rawOutput),
    parentToolCallId,
    isSubagent,
    startedAt,
    updatedAt,
    completedAt,
    streamUpdateCount,
    streamedTerminalOutput,
    streamedTerminalOutputTruncated,
    Object.hash(
      reason,
      canCancel,
      hasCapabilities,
      streamedTerminalId,
      streamedTerminalCwd,
      streamedTerminalExitCode,
      streamedTerminalSignal,
      const DeepCollectionEquality().hash(meta),
      const ListEquality<McpUiAttachment>().hash(mcpUiAttachments),
      hasWholeContent,
      contentTruncated,
      hasUnlistedDiffs,
      const ListEquality<AcpToolContent>().hash(content),
      const ListEquality<AcpToolLocation>().hash(locations),
    ),
  );
}

/// A replaceable entry at its first-seen position in the session history.
@immutable
final class AcpActivityRecord extends AcpTimelineEntry {
  /// Creates an immutable snapshot of one activity.
  const AcpActivityRecord({
    required this.order,
    required this.kind,
    required this.id,
    required this.scope,
    required this.fields,
    required this.body,
    this.contentRevision = 0,
    this.updateSequence = 0,
  });
  @override
  final int order;

  /// Wire family: plan, child, compaction or directed message.
  final String kind;

  /// Agent-owned identifier scoped to this session and activity family.
  final String id;

  /// Owning child session, or null for the root conversation.
  final String? scope;

  /// Retained display fields after applying replacement and clearing rules.
  final AcpJsonMap fields;

  /// Fingerprint of the latest full activity-body replacement, between chunks.
  final int contentRevision;

  /// Monotonic sequence number of the latest update that touched this record.
  ///
  /// Because records stay at their first-seen [order] when patched in place,
  /// [updateSequence] identifies which record was updated most recently.
  final int updateSequence;

  /// Content assembled from snapshots and streamed chunks.
  final AcpMessageEntry body;

  /// This record as it went on in [later], the same one from another timeline,
  /// which can have begun after the first updates. A plan always comes whole.
  /// The result has [order], or that of [later].
  AcpActivityRecord continuedBy(AcpActivityRecord later, {int? order}) {
    final isPlan = kind == 'plan' || kind == 'legacyPlan';
    return AcpActivityRecord(
      order: order ?? later.order,
      kind: later.kind,
      id: later.id,
      scope: later.scope,
      fields: isPlan
          ? later.fields
          : Map.unmodifiable({...fields, ...later.fields}),
      body: isPlan ? later.body : body.continuedBy(later.body),
      contentRevision: isPlan || later.body.isWhole
          ? later.contentRevision
          : contentRevision,
      updateSequence: later.updateSequence,
    );
  }
}

/// An answer sent to the agent during a turn. It has no prompt ID, queue
/// state or echo to reconcile and never starts a new turn.
@immutable
final class AcpQuestionResponseEntry extends AcpTimelineEntry {
  /// Creates an in-memory response with its questions in form order.
  AcpQuestionResponseEntry({
    required this.order,
    required this.sentAt,
    required List<AcpQuestionAnswer> answers,
    this.toolCallId,
    this.parentToolCallId,
  }) : answers = List.unmodifiable(answers);

  @override
  final int order;

  /// When the response was sent.
  final DateTime sentAt;

  /// Requesting tool, used to recover its parent if only retained bridge
  /// history has the original call.
  final String? toolCallId;

  /// The launching tool or standard child group, as on the requesting tool.
  final String? parentToolCallId;

  /// Only the questions answered in this submission.
  final List<AcpQuestionAnswer> answers;
}

/// Records a transition from one in-use model to another in conversation
/// order.
@immutable
final class AcpModelChangeEntry extends AcpTimelineEntry {
  /// Creates a model-change entry.
  const AcpModelChangeEntry({
    required this.order,
    required this.previousModelLabel,
    required this.modelLabel,
    this.previousModelId,
    this.modelId,
    this.changedAt,
  });

  @override
  final int order;

  /// Display label of the model used before the switch.
  final String previousModelLabel;

  /// Display label of the model used after the switch.
  final String modelLabel;

  /// Canonical identifier of the previous model, if known.
  final String? previousModelId;

  /// Canonical identifier of the new model, if known.
  final String? modelId;

  /// When the transition occurred live.
  final DateTime? changedAt;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpModelChangeEntry &&
          order == other.order &&
          previousModelLabel == other.previousModelLabel &&
          modelLabel == other.modelLabel &&
          previousModelId == other.previousModelId &&
          modelId == other.modelId &&
          changedAt == other.changedAt;

  @override
  int get hashCode => Object.hash(
    order,
    previousModelLabel,
    modelLabel,
    previousModelId,
    modelId,
    changedAt,
  );
}

const _childPrefix = 'child\u0000';

/// What the bridge puts in place of content that is too large for a page. It
/// mirrors `acpHistoryLeftOutNote` in
/// `remote/monkeymux/acp_transcript_pages.go`.
const _leftOutNote = '\n\n[Part of this is too large to show here.]\n\n';

/// Internal grouping key for a standard child session.
String acpChildGroup(String sessionId) => '$_childPrefix$sessionId';

/// Extracts the owning child session from a standard child transcript group.
String? acpChildSessionId(String? group) =>
    group != null && group.startsWith(_childPrefix)
    ? group.substring(_childPrefix.length)
    : null;

/// Tool IDs on the wire are only unique within one session.
String acpScopedToolId(String? child, String id) =>
    child == null ? id : 'tool\u0000${child.length}:$child$id';

/// Remembered `title` and `description` from a child session's
/// `subagent_update` patches.
typedef AcpChildLabel = ({String? title, String? description});

/// Remembered runtime identity (`agent`, `providerId`, `model`) from a child
/// session's `subagent_update` patches.
@immutable
final class AcpChildRuntime {
  /// Creates an immutable child runtime snapshot.
  const AcpChildRuntime({
    this.agent,
    this.providerId,
    this.model,
    this.defaultModel,
    this.parentSessionId,
  });

  /// Human-readable agent label (for example `Codex` or `Claude Code`).
  final String? agent;

  /// Canonical provider or short handoff identifier (for example `codex` or
  /// `builtin:codex-acp`).
  final String? providerId;

  /// Explicitly reported model name or identifier (for example `GPT-5.4`).
  final String? model;

  /// Stamped parent-backend default model, used only when neither the child nor
  /// its launching tool reports a model.
  final String? defaultModel;

  /// Announcing parent child session ID when this child is nested inside
  /// another subagent, retained so trimmed nested children inherit from their
  /// parent instead of falling back to the root session.
  final String? parentSessionId;

  /// Whether no runtime metadata is recorded.
  bool get isEmpty =>
      agent == null &&
      providerId == null &&
      model == null &&
      defaultModel == null &&
      parentSessionId == null;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpChildRuntime &&
          agent == other.agent &&
          providerId == other.providerId &&
          model == other.model &&
          defaultModel == other.defaultModel &&
          parentSessionId == other.parentSessionId;

  @override
  int get hashCode =>
      Object.hash(agent, providerId, model, defaultModel, parentSessionId);
}

/// Maximum number of child-session labels retained across timeline trimming.
const int _kMaxRetainedChildLabels = 256;

/// Maximum UTF-16 code units kept for one remembered child label string.
const int _kMaxRetainedChildLabelChars = 256;

String? _normalizeChildLabel(Object? value) {
  if (value is! String) return null;
  final trimmed = value.trim();
  if (trimmed.isEmpty) return null;
  return trimmed.length > _kMaxRetainedChildLabelChars
      ? '${trimmed.substring(0, _kMaxRetainedChildLabelChars - 1)}…'
      : trimmed;
}

/// Immutable snapshot of an ACP v2 agent-owned display terminal
/// (`terminal_update` + `terminal_output_chunk`).
@immutable
final class AcpDisplayTerminal {
  /// Creates a display terminal snapshot.
  const AcpDisplayTerminal({
    required this.terminalId,
    this.command,
    this.cwd,
    this.size,
    this.output = '',
    this.strayBytes = const <int>[],
    this.pendingBytes = const <int>[],
    this.hasWholeOutput = false,
    this.outputTruncated = false,
    this.exitStatus,
    this.canCancel = false,
    this.hasCapabilities = true,
  });

  /// Terminal identifier.
  final String terminalId;

  /// Command line (never logged).
  final String? command;

  /// Working directory (never logged).
  final String? cwd;

  /// Terminal dimensions.
  final AcpTerminalSize? size;

  /// Bounded UTF-8 decoded output (never logged).
  final String output;

  /// The bytes that [output] starts with of a character whose start is not
  /// here. Each of them reads as U+FFFD.
  final List<int> strayBytes;

  /// The bytes of a character after [output] whose rest has yet to arrive.
  final List<int> pendingBytes;

  /// Whether the agent sent all output so far at once, replacing what came
  /// before, so that nothing goes before [output].
  final bool hasWholeOutput;

  /// Whether earlier output was dropped to stay within memory limits.
  final bool outputTruncated;

  /// Terminal exit status, once exited.
  final AcpDisplayTerminalExitStatus? exitStatus;

  /// Whether `terminal/cancel` is allowed for this terminal.
  final bool canCancel;

  /// Whether any update said what [canCancel] is. Without one an earlier copy
  /// of the terminal can know.
  final bool hasCapabilities;

  /// This terminal as it went on in [later], the same one from another
  /// timeline, which can have begun after the first updates.
  ///
  /// The bytes of both are joined, not what they read as: a character can have
  /// been cut in two. The output is what one decoder makes of them.
  AcpDisplayTerminal continuedBy(AcpDisplayTerminal later) {
    final joined = _joinedWith(later);
    final granting = later.hasCapabilities ? later : this;
    return AcpDisplayTerminal(
      terminalId: terminalId,
      command: later.command ?? command,
      cwd: later.cwd ?? cwd,
      size: later.size ?? size,
      output: joined?.output ?? later.output,
      strayBytes: joined?.strayBytes ?? later.strayBytes,
      pendingBytes: joined?.pendingBytes ?? later.pendingBytes,
      hasWholeOutput: later.hasWholeOutput || hasWholeOutput,
      outputTruncated: joined?.truncated ?? later.outputTruncated,
      exitStatus: later.exitStatus ?? exitStatus,
      canCancel: granting.canCancel,
      hasCapabilities: granting.hasCapabilities,
    );
  }

  /// A decoder with the output of this and of [later], or `null` when [later]
  /// has all of it that can be shown.
  AcpV2TerminalDecoder? _joinedWith(AcpDisplayTerminal later) {
    // Often it does, and this takes no time then.
    if (later.hasWholeOutput ||
        strayBytes.isEmpty &&
            pendingBytes.isEmpty &&
            later.output.contains(output, later.strayBytes.length)) {
      return null;
    }
    int charactersIn(String bytes) =>
        bytes.codeUnits.where((byte) => byte & 0xC0 != 0x80).length;
    final here = _bytes;
    final since = later._bytes;
    int? repeated;
    if (latin1.decode(pendingBytes).startsWith(since)) {
      repeated = since.length;
    } else if (later.output.isEmpty || output.length == strayBytes.length) {
      // One has only a part of a character. That is in many, so only where the
      // two meet does it say something.
      repeated = _overlap(here.codeUnits, since.codeUnits);
    } else {
      repeated = _repeatedLength(
        here,
        since,
        isLong: charactersIn(since) >= _certainRepeat,
      );
    }
    if (charactersIn(repeated == null ? here : since.substring(0, repeated)) <
        _certainRepeat) {
      // Something can be missing before what is left of a long output.
      if (later.outputTruncated) return null;
      if (_endsInside(later)) repeated = 0;
    }
    if (repeated == null) return null;
    final joined = AcpV2TerminalDecoder()
      ..restore('', truncated: outputTruncated)
      ..addBytes(latin1.encode('$here${since.substring(repeated)}'));
    // No more came of a character that was unfinished when the command ended.
    if (later.exitStatus != null && later.pendingBytes.isEmpty) joined.flush();
    return joined;
  }

  /// The bytes of the output, each as one character, to be searched like a text.
  String get _bytes => [
    strayBytes,
    utf8.encode(output.substring(strayBytes.length)),
    pendingBytes,
  ].map(latin1.decode).join();

  /// Whether this can end inside a character that goes on in [later].
  bool _endsInside(AcpDisplayTerminal later) {
    final more = later.strayBytes.length;
    if (pendingBytes.isNotEmpty) {
      final missing =
          AcpV2TerminalDecoder.characterLength(pendingBytes.first) -
          pendingBytes.length;
      // With less than it takes, [later] can have nothing else.
      final isAll = more == later.output.length && later.pendingBytes.isEmpty;
      return more == missing || more < missing && isAll;
    }
    return strayBytes.isNotEmpty &&
        strayBytes.length == output.length &&
        strayBytes.length + more <= AcpV2TerminalDecoder.maxStrayBytes;
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpDisplayTerminal &&
          terminalId == other.terminalId &&
          command == other.command &&
          cwd == other.cwd &&
          size == other.size &&
          output == other.output &&
          const ListEquality<int>().equals(strayBytes, other.strayBytes) &&
          const ListEquality<int>().equals(pendingBytes, other.pendingBytes) &&
          hasWholeOutput == other.hasWholeOutput &&
          outputTruncated == other.outputTruncated &&
          exitStatus == other.exitStatus &&
          canCancel == other.canCancel &&
          hasCapabilities == other.hasCapabilities;

  @override
  int get hashCode => Object.hash(
    terminalId,
    command,
    cwd,
    size,
    output,
    const ListEquality<int>().hash(strayBytes),
    const ListEquality<int>().hash(pendingBytes),
    hasWholeOutput,
    outputTruncated,
    exitStatus,
    canCancel,
    hasCapabilities,
  );

  // Never include command, cwd, or output.
  @override
  String toString() =>
      'AcpDisplayTerminal(canCancel: $canCancel, exited: ${exitStatus != null})';
}

/// Immutable snapshot of a session's normalized in-memory timeline.
@immutable
final class AcpTimeline {
  /// Creates a timeline from [entries], defensively copied into an
  /// unmodifiable list.
  AcpTimeline({
    List<AcpTimelineEntry> entries = const <AcpTimelineEntry>[],
    Iterable<AcpMessageEntry> queuedPrompts = const [],
    this.overflowed = false,
    this.source,
    this.cursors = const AcpSessionCursors.empty(),
    this.userMessageAliases = const {},
    Map<String, AcpChildLabel> childLabels = const {},
    Map<String, AcpChildRuntime> childRuntimes = const {},
    Map<String, AcpDisplayTerminal> terminals = const {},
    this.legacyPlanUpdateSequence = 0,
    this.rewinds = 0,
  }) : entries = List<AcpTimelineEntry>.unmodifiable(entries),
       queuedPrompts = List.unmodifiable(queuedPrompts),
       childLabels = Map<String, AcpChildLabel>.unmodifiable(childLabels),
       childRuntimes = Map<String, AcpChildRuntime>.unmodifiable(childRuntimes),
       terminals = Map<String, AcpDisplayTerminal>.unmodifiable(terminals);

  /// Creates the shared empty timeline.
  const AcpTimeline.empty()
    : entries = const <AcpTimelineEntry>[],
      queuedPrompts = const [],
      overflowed = false,
      source = null,
      cursors = const AcpSessionCursors.empty(),
      userMessageAliases = const <String, String>{},
      childLabels = const <String, AcpChildLabel>{},
      childRuntimes = const <String, AcpChildRuntime>{},
      terminals = const <String, AcpDisplayTerminal>{},
      legacyPlanUpdateSequence = 0,
      rewinds = 0;

  /// Conversation history in delivery order.
  final List<AcpTimelineEntry> entries;

  /// Local prompts waiting for dispatch or steering acknowledgement, in FIFO order.
  final List<AcpMessageEntry> queuedPrompts;

  /// Whether bounded-memory limits ever dropped or truncated content for this
  /// session. Once set, this stays `true` for the life of the session: the
  /// dropped history can never be safely reconstructed.
  final bool overflowed;

  /// Identifies the builder that produced this snapshot.
  ///
  /// Entry orders are only comparable between snapshots that share a source.
  /// A rebuilt timeline, such as one a reload replays from scratch, numbers
  /// its entries afresh. Not part of equality.
  final Object? source;

  /// The root session's cursors, anchored to [entries]. A replay that
  /// rebuilds the timeline rebuilds them too.
  final AcpSessionCursors cursors;

  /// The id the agent gave each prompt sent from here, mapped to the local id
  /// its entry keeps, so [cursors] can be placed on it. Empty while there are
  /// no cursors.
  final Map<String, String> userMessageAliases;

  /// Latest `title` and `description` seen for each child session announced in
  /// this timeline, retained even after its launch record is trimmed.
  final Map<String, AcpChildLabel> childLabels;

  /// Latest runtime identity (`agent`, `providerId`, `model`) seen for each
  /// child session announced in this timeline, retained across trimming.
  final Map<String, AcpChildRuntime> childRuntimes;

  /// Latest ACP v2 agent-owned display terminal snapshots keyed by scoped
  /// terminal identifier (`terminalId` for root, scoped for child sessions).
  final Map<String, AcpDisplayTerminal> terminals;

  /// Monotonic sequence assigned to the most recent root ACP v1 [AcpPlanUpdate]
  /// from the same counter as [AcpActivityRecord.updateSequence], so newer v2
  /// `plan_update` records and v1 plans stay strictly ordered.
  final int legacyPlanUpdateSequence;

  /// How many times the agent rewound the conversation, whether or not the
  /// place it went back to is in [entries].
  final int rewinds;

  /// Whether the timeline currently holds no entries.
  bool get isEmpty => entries.isEmpty && queuedPrompts.isEmpty;

  /// Number of entries.
  int get length => entries.length + queuedPrompts.length;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpTimeline &&
          overflowed == other.overflowed &&
          rewinds == other.rewinds &&
          cursors == other.cursors &&
          const MapEquality<String, String>().equals(
            userMessageAliases,
            other.userMessageAliases,
          ) &&
          legacyPlanUpdateSequence == other.legacyPlanUpdateSequence &&
          const ListEquality<AcpTimelineEntry>().equals(
            entries,
            other.entries,
          ) &&
          const ListEquality<AcpMessageEntry>().equals(
            queuedPrompts,
            other.queuedPrompts,
          ) &&
          const MapEquality<String, AcpChildLabel>().equals(
            childLabels,
            other.childLabels,
          ) &&
          const MapEquality<String, AcpChildRuntime>().equals(
            childRuntimes,
            other.childRuntimes,
          ) &&
          const MapEquality<String, AcpDisplayTerminal>().equals(
            terminals,
            other.terminals,
          );

  @override
  int get hashCode => Object.hash(
    overflowed,
    cursors,
    legacyPlanUpdateSequence,
    const ListEquality<AcpTimelineEntry>().hash(entries),
    const ListEquality<AcpMessageEntry>().hash(queuedPrompts),
    const MapEquality<String, AcpChildLabel>().hash(childLabels),
    const MapEquality<String, AcpChildRuntime>().hash(childRuntimes),
    const MapEquality<String, AcpDisplayTerminal>().hash(terminals),
  );
}

/// The tool call or subagent that [entry] is a part of, if any. A subagent goes
/// by its [acpChildGroup].
String? acpTimelineEntryOwner(AcpTimelineEntry entry) {
  final owner = switch (entry) {
    AcpMessageEntry(:final parentToolCallId) ||
    AcpToolCallEntry(:final parentToolCallId) ||
    AcpQuestionResponseEntry(:final parentToolCallId) => parentToolCallId,
    AcpActivityRecord(:final scope?) => acpChildGroup(scope),
    _ => null,
  };
  return owner == null || owner.isEmpty ? null : owner;
}

/// What [acpTimelineEntryOwner] returns for the parts of [entry], or `null`
/// when it can have none.
String? _groupLedBy(AcpTimelineEntry entry) => switch (entry) {
  AcpToolCallEntry(:final toolCallId) => toolCallId,
  AcpActivityRecord(kind: 'child', :final id) => acpChildGroup(id),
  _ => null,
};

/// What says that an entry of one timeline and one of another are the same
/// message, tool call or activity.
///
/// A message the agent gave no id has none in the main conversation. One of a
/// subagent goes by its text.
Object? acpTimelineEntryIdentity(AcpTimelineEntry entry) => switch (entry) {
  AcpToolCallEntry(:final toolCallId) => ('tool', toolCallId),
  AcpActivityRecord(kind: 'child', :final id) => ('child', id),
  AcpActivityRecord(:final kind, :final scope, :final id) => (kind, scope, id),
  AcpMessageEntry(:final messageId?, :final role, :final parentToolCallId)
      when !entry.isLocalPrompt && messageId.isNotEmpty =>
    (role, parentToolCallId, messageId),
  AcpMessageEntry(:final parentToolCallId?, :final role) => (
    role,
    parentToolCallId,
    acpContentSize(entry.content),
    AcpMessageEntry._textOf(entry.content),
  ),
  _ => null,
};

/// [entry] as it went on in [later], which has the same
/// [acpTimelineEntryIdentity]. It has [order], or that of [later].
AcpTimelineEntry acpTimelineEntryContinued(
  AcpTimelineEntry entry,
  AcpTimelineEntry later, {
  int? order,
}) => switch ((entry, later)) {
  (final AcpMessageEntry a, final AcpMessageEntry b) => a.continuedBy(
    b,
    order: order,
  ),
  (final AcpToolCallEntry a, final AcpToolCallEntry b) => a.continuedBy(
    b,
    order: order,
  ),
  (final AcpActivityRecord a, final AcpActivityRecord b) => a.continuedBy(
    b,
    order: order,
  ),
  _ => later,
};

/// A content block was too large to retain in full; a small marker replaces
/// the truncated portion so the timeline stays within its byte budget.
const _truncationMarkerText = '\n… (truncated to stay within memory limits)';

final Expando<int> _contentBlockByteCache = Expando<int>(
  'ACP content block approximate bytes',
);
final Expando<int> _timelineEntryByteCache = Expando<int>(
  'ACP timeline entry approximate bytes',
);

/// Computes the exact UTF-8 byte length of [text] without allocating a buffer.
int _utf8ByteLength(String text) {
  final length = text.length;
  var bytes = 0;
  for (var i = 0; i < length; i++) {
    final unit = text.codeUnitAt(i);
    if (unit < 0x80) {
      bytes += 1;
    } else if (unit < 0x800) {
      bytes += 2;
    } else if ((unit & 0xFC00) == 0xD800 &&
        i + 1 < length &&
        (text.codeUnitAt(i + 1) & 0xFC00) == 0xDC00) {
      bytes += 4;
      i++;
    } else {
      bytes += 3;
    }
  }
  return bytes;
}

/// Computes the exact UTF-8 byte length of `jsonEncode(text)` without allocating.
int _jsonStringUtf8ByteLength(String text) {
  final length = text.length;
  var bytes = 2; // surrounding quotes
  for (var i = 0; i < length; i++) {
    final unit = text.codeUnitAt(i);
    if (unit < 0x80) {
      if (unit >= 0x20 && unit != 0x22 && unit != 0x5C) {
        bytes += 1;
      } else if (unit == 0x22 ||
          unit == 0x5C ||
          unit == 0x08 ||
          unit == 0x09 ||
          unit == 0x0A ||
          unit == 0x0C ||
          unit == 0x0D) {
        bytes += 2;
      } else {
        bytes += 6; // \u00xx
      }
    } else if (unit < 0x800) {
      bytes += 2;
    } else if ((unit & 0xFC00) == 0xD800 &&
        i + 1 < length &&
        (text.codeUnitAt(i + 1) & 0xFC00) == 0xDC00) {
      bytes += 4;
      i++;
    } else {
      bytes += 3;
    }
  }
  return bytes;
}

/// Approximates the retained byte footprint of [block].
///
/// This is only used to bound memory, not for wire transfer. Large image
/// payloads are measured directly; other blocks use their JSON encoding. Since
/// immutable blocks are shared by every successive streaming-message copy, the
/// weak identity cache prevents re-encoding all prior chunks on every append.
int approximateContentBlockBytes(AcpContentBlock block) {
  final cached = _contentBlockByteCache[block];
  if (cached != null) return cached;
  final bytes = switch (block) {
    AcpTextContent() => _approximateTextContentBytes(block),
    // Base64 image data is ASCII. Avoid materializing another multi-megabyte
    // JSON string solely to estimate images this timeline already retains.
    AcpImageContent() =>
      block.dataLength +
          _utf8ByteLength(block.mimeType) +
          _utf8ByteLength(block.uri ?? '') +
          _approximateJsonBytes(block.annotations?.toJson()) +
          _approximateJsonBytes(block.meta) +
          _approximateJsonBytes(block.extensions) +
          256,
    AcpAudioContent() =>
      block.data.length +
          _utf8ByteLength(block.mimeType) +
          _approximateJsonBytes(block.annotations?.toJson()) +
          _approximateJsonBytes(block.meta) +
          _approximateJsonBytes(block.extensions) +
          256,
    _ => _encodedContentBlockBytes(block),
  };
  _contentBlockByteCache[block] = bytes;
  return bytes;
}

int _approximateTextContentBytes(AcpTextContent block) {
  // Exact match for `{"type":"text","text":<json>}` (23 bytes of JSON framing
  // around the quoted text string), plus optional annotations/meta/extensions.
  var bytes = 23 + _jsonStringUtf8ByteLength(block.text);
  if (block.annotations != null) {
    bytes += 15 + _approximateJsonBytes(block.annotations!.toJson());
  }
  if (block.meta.isNotEmpty) {
    bytes += 9 + _approximateJsonBytes(block.meta);
  }
  if (block.extensions.isNotEmpty) {
    bytes += _approximateJsonBytes(block.extensions);
  }
  return bytes;
}

int _encodedContentBlockBytes(AcpContentBlock block) {
  try {
    return _utf8ByteLength(jsonEncode(block.toJson()));
  } on Object {
    return 256;
  }
}

final Expando<int> _streamedOutputByteCache = Expando<int>(
  'ACP tool streamed output bytes',
);
final Expando<int> _jsonObjectByteCache = Expando<int>(
  'ACP immutable JSON object bytes',
);
final Expando<int> _toolContentByteCache = Expando<int>(
  'ACP tool content bytes',
);
final Expando<int> _toolLocationByteCache = Expando<int>(
  'ACP tool location bytes',
);

int _utf8ByteLengthRange(String value, int start, int end) {
  var bytes = 0;
  for (var i = start; i < end; i++) {
    final unit = value.codeUnitAt(i);
    if (unit < 0x80) {
      bytes += 1;
    } else if (unit < 0x800) {
      bytes += 2;
    } else if (unit >= 0xD800 &&
        unit <= 0xDBFF &&
        i + 1 < end &&
        value.codeUnitAt(i + 1) >= 0xDC00 &&
        value.codeUnitAt(i + 1) <= 0xDFFF) {
      bytes += 4;
      i += 1;
    } else {
      bytes += 3;
    }
  }
  return bytes;
}

/// UTF-8 cost of retaining both sides of a file comparison.
int acpDiffSourceBytes(String? oldText, String newText) =>
    _utf8ByteLength(oldText ?? '') + _utf8ByteLength(newText);

int _approximateToolContentBytes(AcpToolContent content) =>
    _toolContentByteCache[content] ??=
        _approximateJsonBytes(content.meta) +
        _approximateJsonBytes(content.extensions) +
        switch (content) {
          AcpToolContentBlock(:final content) => approximateContentBlockBytes(
            content,
          ),
          AcpToolDiff(
            :final path,
            :final oldText,
            :final newText,
            :final changes,
            :final patch,
          ) =>
            _utf8ByteLength(path) +
                acpDiffSourceBytes(oldText, newText) +
                (patch == null
                    ? 0
                    : _utf8ByteLength(patch.text) +
                          _utf8ByteLength(patch.format) +
                          _approximateJsonBytes(patch.meta) +
                          _approximateJsonBytes(patch.extensions) +
                          16) +
                changes.fold<int>(
                  0,
                  (sum, c) =>
                      sum +
                      _utf8ByteLength(c.path) +
                      _utf8ByteLength(c.oldPath ?? '') +
                      _utf8ByteLength(c.operation) +
                      _utf8ByteLength(c.fileType ?? '') +
                      _utf8ByteLength(c.mimeType ?? '') +
                      _approximateJsonBytes(c.meta) +
                      _approximateJsonBytes(c.extensions) +
                      32,
                ),
          AcpToolTerminal(:final terminalId) => terminalId.length + 16,
          AcpToolSessionReference(:final sessionId) => sessionId.length + 16,
          AcpUnknownToolContent(:final raw) => _approximateJsonBytes(raw),
        };

int _approximateJsonBytes(Object? value) {
  if (value == null) return 4;
  if (value is Map) {
    if (value.isEmpty) return 2;
    return _jsonObjectByteCache[value] ??= _encodeJsonBytes(value);
  }
  if (value is List) {
    if (value.isEmpty) return 2;
    return _jsonObjectByteCache[value] ??= _encodeJsonBytes(value);
  }
  if (value is String) return _jsonStringUtf8ByteLength(value);
  return _encodeJsonBytes(value);
}

int _encodeJsonBytes(Object value) {
  try {
    return _utf8ByteLength(jsonEncode(value));
  } on Object {
    return 256;
  }
}

int _approximateMessageBytes(AcpMessageEntry entry) {
  final cached = _timelineEntryByteCache[entry];
  if (cached != null) return cached;
  var total =
      (entry.messageId?.length ?? 0) + (entry.parentToolCallId?.length ?? 0);
  for (final block in entry.content) {
    total += approximateContentBlockBytes(block);
  }
  _timelineEntryByteCache[entry] = total;
  return total;
}

int _approximateToolLocationBytes(AcpToolLocation location) =>
    _toolLocationByteCache[location] ??=
        _utf8ByteLength(location.path) +
        32 +
        _approximateJsonBytes(location.meta) +
        _approximateJsonBytes(location.extensions);

int _approximateToolCallBytes(AcpToolCallEntry entry) {
  final cached = _timelineEntryByteCache[entry];
  if (cached != null) return cached;
  final streamedOutput = entry.streamedTerminalOutput;
  final streamedOutputBytes = streamedOutput == null
      ? 0
      : (_streamedOutputByteCache[entry] ??= _utf8ByteLength(streamedOutput));
  var total =
      entry.toolCallId.length +
      (entry.parentToolCallId?.length ?? 0) +
      _utf8ByteLength(entry.title ?? '') +
      _utf8ByteLength(entry.name ?? '') +
      _utf8ByteLength(entry.reason ?? '') +
      streamedOutputBytes +
      _utf8ByteLength(entry.streamedTerminalId ?? '') +
      _utf8ByteLength(entry.streamedTerminalCwd ?? '') +
      _utf8ByteLength(entry.streamedTerminalSignal ?? '') +
      _approximateJsonBytes(entry.rawInput) +
      _approximateJsonBytes(entry.rawOutput) +
      (entry.meta.isEmpty ? 0 : _approximateJsonBytes(entry.meta));
  for (final content in entry.content) {
    total += _approximateToolContentBytes(content);
  }
  for (final location in entry.locations) {
    total += _approximateToolLocationBytes(location);
  }
  for (final attachment in entry.mcpUiAttachments) {
    total += attachment.approximateBytes;
  }
  _timelineEntryByteCache[entry] = total;
  return total;
}

/// Approximates the retained byte footprint of one timeline entry.
int approximateTimelineEntryBytes(AcpTimelineEntry entry) => switch (entry) {
  AcpActivityRecord() =>
    _approximateMessageBytes(entry.body) +
        _approximateJsonBytes(entry.fields) +
        entry.id.length +
        (entry.scope?.length ?? 0),
  AcpQuestionResponseEntry() =>
    _utf8ByteLength(entry.toolCallId ?? '') +
        _utf8ByteLength(entry.parentToolCallId ?? '') +
        entry.answers.fold<int>(
          0,
          (bytes, item) =>
              bytes +
              _utf8ByteLength(item.question) +
              _utf8ByteLength(item.answer ?? '') +
              _utf8ByteLength(item.note ?? ''),
        ),
  AcpModelChangeEntry() =>
    _utf8ByteLength(entry.previousModelLabel) +
        _utf8ByteLength(entry.modelLabel) +
        _utf8ByteLength(entry.previousModelId ?? '') +
        _utf8ByteLength(entry.modelId ?? '') +
        32,
  AcpMessageEntry() => _approximateMessageBytes(entry),
  AcpToolCallEntry() => _approximateToolCallBytes(entry),
};

/// Approximates the retained byte footprint of [timeline]: its entries, its
/// queued prompts and the output of its terminals.
int approximateTimelineBytes(AcpTimeline timeline) {
  var total = 0;
  for (final entry in timeline.entries) {
    total += approximateTimelineEntryBytes(entry);
  }
  for (final queued in timeline.queuedPrompts) {
    total += approximateTimelineEntryBytes(queued);
  }
  for (final terminal in timeline.terminals.values) {
    total += terminal.output.length + (terminal.command?.length ?? 0);
  }
  return total;
}

const _assistantOnlyAnnotations = AcpAnnotations(audience: ['assistant']);

AcpAnnotations? _preservedRestrictedAnnotations(AcpAnnotations? annotations) {
  final audience = annotations?.audience;
  if (audience != null && audience.isNotEmpty && !audience.contains('user')) {
    return _assistantOnlyAnnotations;
  }
  return null;
}

/// Truncates the text of [block] to at most [maxBytes] UTF-8 bytes, appending
/// a safe marker. Embedded resources drop their oversized payload while
/// keeping their URI and MIME metadata when that compact shell fits; other
/// non-text blocks are replaced by a small placeholder because their binary
/// payload cannot be partially truncated safely.
AcpContentBlock _truncatedContentBlock(
  AcpContentBlock block,
  int maxBytes, {
  int? maxMetadataBytes,
}) {
  final preservedAnnotations = _preservedRestrictedAnnotations(
    block.annotations,
  );
  if (block is AcpTextContent) {
    final bytes = utf8.encode(block.text);
    final minimal = AcpTextContent(
      block.text,
      annotations: preservedAnnotations,
    );
    if (approximateContentBlockBytes(minimal) <= maxBytes) return minimal;
    final markerBytes = approximateContentBlockBytes(
      AcpTextContent(_truncationMarkerText, annotations: preservedAnnotations),
    );
    var keep = math.min(bytes.length, math.max(0, maxBytes - markerBytes));
    while (true) {
      final truncated = AcpTextContent(
        utf8.decode(bytes.sublist(0, keep), allowMalformed: true) +
            _truncationMarkerText,
        annotations: preservedAnnotations,
      );
      final excess = approximateContentBlockBytes(truncated) - maxBytes;
      if (excess <= 0 || keep == 0) return truncated;
      keep = math.max(0, keep - excess);
    }
  }
  if (block is AcpResourceContent) {
    final compacted = _compactedResourceContent(
      block,
      maxBytes,
      maxMetadataBytes: maxMetadataBytes ?? maxBytes,
      annotations: preservedAnnotations,
    );
    if (compacted != null) return compacted;
  }
  return AcpTextContent(
    '[content omitted to stay within memory limits]',
    annotations: preservedAnnotations,
  );
}

AcpResourceContent? _compactedResourceContent(
  AcpResourceContent block,
  int maxBytes, {
  required int maxMetadataBytes,
  AcpAnnotations? annotations,
}) {
  final originalBytes = approximateContentBlockBytes(block);
  final resource = block.resource;
  if (resource is AcpBlobResource) {
    final stripped = AcpResourceContent(
      resource: AcpBlobResource(
        uri: resource.uri,
        blob: '',
        mimeType: resource.mimeType,
      ),
      annotations: annotations,
    );
    final strippedBytes = approximateContentBlockBytes(stripped);
    if (strippedBytes < originalBytes && strippedBytes <= maxMetadataBytes) {
      return stripped;
    }
    return null;
  }
  if (resource is AcpTextResource) {
    final empty = AcpResourceContent(
      resource: AcpTextResource(
        uri: resource.uri,
        text: '',
        mimeType: resource.mimeType,
      ),
      annotations: annotations,
    );
    final emptyBytes = approximateContentBlockBytes(empty);
    if (emptyBytes > maxMetadataBytes) {
      return null;
    }
    final bytes = utf8.encode(resource.text);
    final markerOnly = AcpResourceContent(
      resource: AcpTextResource(
        uri: resource.uri,
        text: _truncationMarkerText,
        mimeType: resource.mimeType,
      ),
      annotations: annotations,
    );
    final markerOnlyBytes = approximateContentBlockBytes(markerOnly);
    var compacted = empty;
    if (markerOnlyBytes <= maxBytes) {
      var keep = math.min(bytes.length, maxBytes - markerOnlyBytes);
      while (true) {
        final candidate = AcpResourceContent(
          resource: AcpTextResource(
            uri: resource.uri,
            text:
                utf8.decode(bytes.sublist(0, keep), allowMalformed: true) +
                _truncationMarkerText,
            mimeType: resource.mimeType,
          ),
          annotations: annotations,
        );
        final excess = approximateContentBlockBytes(candidate) - maxBytes;
        if (excess <= 0) {
          compacted = candidate;
          break;
        }
        if (keep == 0) {
          compacted = empty;
          break;
        }
        keep = math.max(0, keep - excess);
      }
    }
    final compactedBytes = approximateContentBlockBytes(compacted);
    if (compactedBytes < originalBytes && compactedBytes <= maxMetadataBytes) {
      return compacted;
    }
    return null;
  }
  return null;
}

({int index, AcpContentBlock replacement, int replacementBytes})?
_largestShrinkableNonTextBlock(
  List<AcpContentBlock> content,
  List<int> unprotected, {
  required int total,
  required int limit,
}) {
  int? bestIndex;
  var bestBytes = 0;
  for (final index in unprotected) {
    final block = content[index];
    if (block is AcpTextContent || block is AcpResourceLinkContent) continue;
    // Leave already-compacted resource shells alone so their attachment chip
    // stays intact while remaining blocks are evaluated.
    if (block is AcpResourceContent &&
        block.annotations ==
            _preservedRestrictedAnnotations(block.annotations) &&
        block.meta.isEmpty &&
        block.extensions.isEmpty) {
      final resource = block.resource;
      if ((resource is AcpBlobResource && resource.blob.isEmpty) ||
          (resource is AcpTextResource && resource.text.isEmpty)) {
        continue;
      }
    }
    final bytes = approximateContentBlockBytes(block);
    if (bytes > bestBytes) {
      bestBytes = bytes;
      bestIndex = index;
    }
  }
  if (bestIndex == null) return null;
  final block = content[bestIndex];
  final otherBytes = total - bestBytes;
  final replacement = _truncatedContentBlock(
    block,
    math.max(0, limit - otherBytes),
    maxMetadataBytes: limit,
  );
  final replacementBytes = approximateContentBlockBytes(replacement);
  if (replacementBytes >= bestBytes) return null;
  return (
    index: bestIndex,
    replacement: replacement,
    replacementBytes: replacementBytes,
  );
}

/// Matches an echoed prompt against the original blocks, even if the transcript
/// clipped the display copy or agent output separates two chunks.
final class _PromptEcho {
  _PromptEcho(this.blocks)
    : bytes = blocks.fold<int>(
        0,
        (total, block) => total + approximateContentBlockBytes(block),
      );

  _PromptEcho._copy(_PromptEcho other)
    : blocks = other.blocks,
      bytes = other.bytes,
      index = other.index,
      textOffset = other.textOffset,
      remoteId = other.remoteId,
      remoteIdAuthoritative = other.remoteIdAuthoritative;

  final List<AcpContentBlock> blocks;
  final int bytes;
  int index = 0;
  int textOffset = 0;
  String? remoteId;
  bool remoteIdAuthoritative = false;

  bool get complete => index == blocks.length;

  _PromptEcho? advance(AcpContentBlock chunk, String? id) {
    if (complete || (remoteId != null && id != null && remoteId != id)) {
      return null;
    }
    final block = blocks[index];
    if (block is AcpTextContent && chunk is AcpTextContent) {
      if ((chunk.text.isEmpty && block.text.isNotEmpty) ||
          !block.text.startsWith(chunk.text, textOffset)) {
        return null;
      }
    } else if (block is AcpImageContent && chunk is AcpImageContent) {
      // What the bridge kept of the prompt can lack the picture.
      if (!block.matches(chunk)) return null;
    } else if (!const DeepCollectionEquality().equals(
      block.toJson(),
      chunk.toJson(),
    )) {
      return null;
    }
    return _PromptEcho._copy(this)..consume(chunk, id);
  }

  void consume(AcpContentBlock chunk, String? id) {
    remoteId ??= id;
    final block = blocks[index];
    if (block is AcpTextContent && chunk is AcpTextContent) {
      textOffset += chunk.text.length;
      if (textOffset < block.text.length) return;
    }
    textOffset = 0;
    index++;
  }
}

/// Snapshot of a pending local prompt's live echo progress.
@immutable
final class AcpPendingPromptEcho {
  /// Creates a snapshot of a pending local prompt's live echo progress.
  const AcpPendingPromptEcho({
    required this.localMessageId,
    required this.index,
    required this.textOffset,
    this.remoteMessageId,
    this.remoteMessageIdAuthoritative = false,
    this.fromAmbiguousOther = false,
  });

  /// Local message identifier awaiting echo completion.
  final String localMessageId;

  /// Index of the next content block awaiting echo matching.
  final int index;

  /// Character offset within the current text block already matched.
  final int textOffset;

  /// Remote message identifier already observed for this echo, if any.
  final String? remoteMessageId;

  /// Whether [remoteMessageId] was confirmed by a prompt acknowledgement.
  final bool remoteMessageIdAuthoritative;

  /// Whether [index], [textOffset], and [remoteMessageId] came from an
  /// ambiguous chunk match shared with a prompt of different content.
  final bool fromAmbiguousOther;
}

final class _EchoedRemoteUserMessage {
  _EchoedRemoteUserMessage({
    required this.localMessageId,
    List<AcpContentBlock>? originalLocalContent,
    this.authoritative = false,
    List<AcpContentBlock>? editedContent,
  }) : _originalLocalContent = authoritative || originalLocalContent == null
           ? null
           : List<AcpContentBlock>.unmodifiable(originalLocalContent),
       _editedContent = authoritative || editedContent == null
           ? null
           : List<AcpContentBlock>.unmodifiable(editedContent) {
    _retainedBytes =
        _approximateBlocksBytes(_originalLocalContent) +
        _approximateBlocksBytes(_editedContent);
  }

  String localMessageId;
  bool authoritative;
  List<AcpContentBlock>? _originalLocalContent;
  List<AcpContentBlock>? _editedContent;
  int _retainedBytes = 0;

  List<AcpContentBlock>? get originalLocalContent => _originalLocalContent;
  List<AcpContentBlock>? get editedContent => _editedContent;
  int get retainedBytes => _retainedBytes;

  void setEditedContent(List<AcpContentBlock>? blocks) {
    if (authoritative || blocks == null) {
      _editedContent = null;
    } else {
      _editedContent = List<AcpContentBlock>.unmodifiable(blocks);
    }
    _retainedBytes =
        _approximateBlocksBytes(_originalLocalContent) +
        _approximateBlocksBytes(_editedContent);
  }

  void markAuthoritative() {
    authoritative = true;
    releasePayloads();
  }

  void releasePayloads() {
    _originalLocalContent = null;
    _editedContent = null;
    _retainedBytes = 0;
  }

  static int _approximateBlocksBytes(List<AcpContentBlock>? blocks) {
    if (blocks == null) return 0;
    return blocks.fold<int>(
      0,
      (total, block) => total + approximateContentBlockBytes(block),
    );
  }
}

final class _DisplacedRemoteUserEcho {
  _DisplacedRemoteUserEcho({required this.binding, this.partialEcho});

  final _EchoedRemoteUserMessage binding;
  final _PromptEcho? partialEcho;

  int get retainedBytes => binding.retainedBytes + (partialEcho?.bytes ?? 0);
}

/// Incrementally builds an [AcpTimeline] from streamed ACP session updates.
///
/// The builder groups user/agent/thought content chunks by message identifier
/// and merges tool calls by tool-call identifier while preserving first-seen
/// ordering. It only handles the content-bearing updates; session-scoped
/// updates such as plans, usage, commands, and configuration are tracked on
/// [AcpSessionState] instead. Unknown updates are ignored so forward-compatible
/// protocol data never corrupts the timeline.
class AcpTimelineBuilder {
  /// Creates a timeline builder bounded by [limits].
  ///
  /// Its first entry gets [firstOrder]. An earlier part of a conversation
  /// that is built on its own counts from below the orders of the rest.
  AcpTimelineBuilder({
    AcpTimelineLimits limits = const AcpTimelineLimits(),
    Map<String, AcpToolCallEntry> toolCallDefaults = const {},
    DateTime Function()? clock,
    bool recordTimestamps = true,
    int firstOrder = 0,
  }) : _limits = limits,
       _toolCallDefaults = Map.of(toolCallDefaults),
       _clock = clock ?? DateTime.now,
       _recordTimestamps = recordTimestamps,
       _nextOrder = firstOrder,
       _nextActivityUpdateSequence = firstOrder,
       _reconciledThroughOrder = firstOrder - 1,
       _turnStartOrder = firstOrder;

  final AcpTimelineLimits _limits;
  final Object _source = Object();
  final List<AcpTimelineEntry> _entries = <AcpTimelineEntry>[];

  /// How many entries were dropped from the start of [_entries] since
  /// [_rebuildIndexes].
  ///
  /// [_toolCallPositions] and [_openMessages] count these too, so that
  /// dropping the oldest entry moves no position: an entry's index in
  /// [_entries] is its position less this.
  int _dropped = 0;

  /// The position of the newest entry of each tool call.
  final _toolCallPositions = <String, int>{};
  final Map<String, AcpToolCallEntry> _toolCallDefaults;
  DateTime Function() _clock;
  final bool _recordTimestamps;
  final _queuedPrompts = <String, AcpMessageEntry>{};
  int _nextOrder;
  // Avoid scanning the history for local answers during ordinary replays.
  int _lastResponseOrder = -1;
  int _nextActivityUpdateSequence;
  int _legacyPlanUpdateSequence = 0;
  final _openMessages = <String?, ({int position, int order, bool plain})>{};
  int? _lastChunkOrder;
  // An echo adopts the replayed row's earlier order. Its later chunks and
  // edits must never consume a second replayed prompt.
  int _reconciledThroughOrder;
  int _turnStartOrder;
  var _rewinds = 0;

  /// The first order after the rewind while [takeRewound] is awaited.
  int? _rewoundOrder;

  /// What the messages of subagents that were open at [awaitRewound] went by
  /// then, by their order. One without an ID goes by its text, and goes on.
  final _openAtRewind = <int, Object?>{};
  ({int order, int target})? _ambiguousReplayEcho;
  AcpJsonMap? _openTailMeta;
  AcpJsonMap? _openTailExtensions;
  int _totalBytes = 0;
  bool _overflowed = false;
  int _nextLocalUserMessageId = 0;
  String? _pendingLocalUserMessageId;
  // A steer may be echoed after more output from the original turn.
  final _promptEchoes = <String, _PromptEcho>{};
  // Several local prompts may share the chunks received so far. Their
  // speculative positions share the original content until one wins.
  final _ambiguousEchoes = <String, _PromptEcho>{};
  // Remote user_message IDs already bound to local prompts when their first
  // echo arrived (including before the prompt ACK correlates them).
  final _echoedRemoteUserMessages = <String, _EchoedRemoteUserMessage>{};
  final _authoritativeRemoteIdsByLocal = <String, String>{};
  final _displacedEchoes = <String, _DisplacedRemoteUserEcho>{};
  static const _kMaxEchoedRemoteUserMessageIds = 512;
  static const _kMaxDisplacedEchoes = 64;
  bool _suppressingUserEcho = false;
  String? _suppressedUserEchoMessageId;
  final _cursors = AcpSessionCursorTracker();
  final _childLabels = <String, AcpChildLabel>{};
  final _childRuntimes = <String, AcpChildRuntime>{};
  final _evictedChildren = <String>{};
  final _terminals = <String, _MutableDisplayTerminal>{};
  static const _kMaxRetainedTerminals = 256;

  /// Latest `title` and `description` seen for each announced child session.
  Map<String, AcpChildLabel> get childLabels => Map.unmodifiable(_childLabels);

  /// Latest runtime identity (`agent`, `providerId`, `model`) seen for each
  /// announced child session.
  Map<String, AcpChildRuntime> get childRuntimes =>
      Map.unmodifiable(_childRuntimes);

  /// Whether any transcript entries have been collected.
  bool get isEmpty => _entries.isEmpty;

  /// Whether a load brought history beyond answers sent on this device.
  bool get hasReplayedHistory =>
      _entries.any((entry) => entry is! AcpQuestionResponseEntry);

  /// Gives this builder the clock of the isolate that now owns it. A builder
  /// filled on a worker isolate was created with that isolate's clock.
  // ignore: use_setters_to_change_properties
  void rebindClock(DateTime Function() clock) => _clock = clock;

  /// Appends a locally submitted user prompt so it is visible immediately even
  /// when the ACP provider does not echo user messages.
  ///
  /// Returns the local message identifier used by [removeLocalUserPrompt] if
  /// submission fails.
  String appendLocalUserPrompt(
    List<AcpContentBlock> content, {
    bool queued = false,
  }) {
    final messageId = '$_localUserMessageIdPrefix${_nextLocalUserMessageId++}';
    final entry = _boundedMessageEntry(
      AcpMessageEntry(
        role: AcpMessageRole.user,
        order: queued ? -1 : _nextOrder++,
        messageId: messageId,
        queued: queued,
        // A prompt this client sends is always live.
        startedAt: _clock(),
        content: content,
      ),
    );
    if (queued) {
      _queuedPrompts[messageId] = entry;
    } else {
      _totalBytes += approximateTimelineEntryBytes(entry);
      _entries.add(entry);
      _openMessages.remove(null);
      _clearPendingUserEcho();
      _pendingLocalUserMessageId = messageId;
      _promptEchoes.clear();
      _ambiguousEchoes.clear();
      _rememberPromptEcho(messageId, content);
    }
    _enforceLimits();
    return messageId;
  }

  /// Appends a prompt another client sent the agent, to show here as that
  /// client shows it. The agent may echo it as it echoes this client's own
  /// prompts, and the echo is then taken for this entry.
  ///
  /// Unlike [appendLocalUserPrompt] this keeps the echoes this client still
  /// waits for: the other client's prompt can arrive before the agent echoes
  /// one this client sent.
  String appendPeerUserPrompt(List<AcpContentBlock> content) {
    final messageId = '$_localUserMessageIdPrefix${_nextLocalUserMessageId++}';
    final entry = _boundedMessageEntry(
      AcpMessageEntry(
        role: AcpMessageRole.user,
        order: _nextOrder++,
        messageId: messageId,
        startedAt: _clock(),
        content: content,
      ),
    );
    _totalBytes += approximateTimelineEntryBytes(entry);
    _entries.add(entry);
    _openMessages.remove(null);
    _pendingLocalUserMessageId ??= messageId;
    _rememberPromptEcho(messageId, content);
    _enforceLimits();
    return messageId;
  }

  /// Records a delivered reply between the agent's preceding and following
  /// output. The prompt queue and the current turn are unaffected.
  void appendQuestionResponse(
    List<AcpQuestionAnswer> answers, {
    String? childSessionId,
    String? toolCallId,
    String? parentToolCallId,
    DateTime? sentAt,
  }) {
    if (answers.isEmpty) return;
    // A legacy subagent shares the root session. The agent can name its
    // parent on the initial tool call and omit it on the question itself.
    var parent = parentToolCallId;
    if (childSessionId != null) {
      parent = acpChildGroup(childSessionId);
    } else if (_toolCallIndex(toolCallId) case final index?) {
      parent ??= (_entries[index] as AcpToolCallEntry).parentToolCallId;
    }
    final entry = AcpQuestionResponseEntry(
      order: _nextOrder++,
      answers: answers,
      toolCallId: toolCallId,
      parentToolCallId: parent,
      sentAt: sentAt ?? _clock(),
    );
    final bytes = approximateTimelineEntryBytes(entry);
    if (bytes > _limits.maxEntryBytes) {
      _overflowed = true;
      return;
    }
    _entries.add(entry);
    _totalBytes += bytes;
    _lastResponseOrder = entry.order;
    if (_openMessages[childSessionId] case final open?
        when (_entries[open.position - _dropped] as AcpMessageEntry)
                .parentToolCallId ==
            parent) {
      _openMessages.remove(childSessionId);
    }
    _enforceLimits();
  }

  /// Appends a model-change marker at the current conversation tail, or
  /// inserts it immediately before the user message identified by
  /// [beforeMessageId] when present.
  ///
  /// Returns the entry's [AcpModelChangeEntry.order] so callers can roll it
  /// back if a prompt fails before admission.
  int appendModelChange({
    required String previousModelLabel,
    required String modelLabel,
    String? previousModelId,
    String? modelId,
    String? beforeMessageId,
  }) {
    final order = _nextOrder++;
    final entry = AcpModelChangeEntry(
      order: order,
      previousModelLabel: previousModelLabel,
      modelLabel: modelLabel,
      previousModelId: previousModelId,
      modelId: modelId,
      changedAt: _clock(),
    );
    _totalBytes += approximateTimelineEntryBytes(entry);
    final insertIndex = beforeMessageId == null
        ? -1
        : _entries.indexWhere(
            (candidate) =>
                candidate is AcpMessageEntry &&
                candidate.role == AcpMessageRole.user &&
                candidate.messageId == beforeMessageId,
          );
    if (insertIndex >= 0) {
      _entries.insert(insertIndex, entry);
      _rebuildIndexes();
    } else {
      _entries.add(entry);
      _openMessages.remove(null);
    }
    _enforceLimits();
    return order;
  }

  /// Removes a model-change marker by [order] when its prompt rolls back
  /// before admission.
  void removeModelChange(int order) {
    final index = _entries.indexWhere(
      (entry) => entry is AcpModelChangeEntry && entry.order == order,
    );
    if (index >= 0) {
      _totalBytes -= approximateTimelineEntryBytes(_entries.removeAt(index));
      _rebuildIndexes();
    }
  }

  /// Shows a prompt that waits in a queue this client does not keep, such as
  /// the bridge's, as waiting here under [messageId].
  void adoptQueuedUserPrompt(String messageId, List<AcpContentBlock> content) {
    _queuedPrompts[messageId] = _boundedMessageEntry(
      AcpMessageEntry(
        role: AcpMessageRole.user,
        order: -1,
        messageId: messageId,
        queued: true,
        startedAt: _clock(),
        content: content,
      ),
    );
  }

  /// Puts the waiting prompts in [order]. One that [order] leaves out keeps
  /// its place after those it names.
  void reorderQueuedUserPrompts(List<String> order) {
    final waiting = Map<String, AcpMessageEntry>.of(_queuedPrompts);
    _queuedPrompts.clear();
    for (final id in order) {
      final entry = waiting.remove(id);
      if (entry != null) _queuedPrompts[id] = entry;
    }
    _queuedPrompts.addAll(waiting);
  }

  /// Moves the prompt waiting under [messageId] into the conversation as one
  /// another client sent the agent, and returns whether one waited there.
  ///
  /// Like [appendPeerUserPrompt] this keeps the echoes this client still
  /// waits for.
  bool markPeerUserPromptSent(String messageId, List<AcpContentBlock> content) {
    if (!_promoteQueuedPromptIfPresent(messageId)) return false;
    _pendingLocalUserMessageId ??= messageId;
    _rememberPromptEcho(messageId, content);
    _enforceLimits();
    return true;
  }

  /// Marks a queued local prompt as dispatched to the agent.
  ///
  /// This is a turn boundary: a late unlabelled chunk from the previous turn
  /// may have reopened a message, and the new turn must not append to it.
  AcpTimeline markLocalUserPromptDispatched(
    String messageId,
    List<AcpContentBlock> content,
  ) {
    _clearPendingUserEcho();
    _promptEchoes.clear();
    _ambiguousEchoes.clear();
    _rememberPromptEcho(messageId, content);
    _pendingLocalUserMessageId = messageId;
    return markLocalUserPromptSent(messageId, content: content);
  }

  /// Ends the root conversation's open message at a prompt's response.
  ///
  /// An agent can start a turn on its own later, for example to answer an
  /// event from background work. Its chunks may carry no message id, and must
  /// start a new message rather than extend the finished reply.
  AcpTimeline closeOpenMessage() {
    _openMessages.remove(null);
    return snapshot();
  }

  /// Allows the provider to echo a steer between chunks of the active reply.
  void expectSteerEcho(String messageId, List<AcpContentBlock> content) =>
      _rememberPromptEcho(messageId, content);

  /// Returns pending live echoes whose full content matches [content],
  /// preserving any partial chunk progress and observed remote message ID.
  List<AcpPendingPromptEcho> pendingPromptEchoesMatching(
    List<AcpContentBlock> content,
  ) {
    if (_promptEchoes.isEmpty || content.isEmpty) return const [];
    const equality = DeepCollectionEquality();
    final matchingIds = <String>{};
    for (final MapEntry(:key, :value) in _promptEchoes.entries) {
      if (value.blocks.length != content.length) continue;
      var same = true;
      for (var i = 0; i < content.length; i++) {
        if (!equality.equals(value.blocks[i].toJson(), content[i].toJson())) {
          same = false;
          break;
        }
      }
      if (same) matchingIds.add(key);
    }
    if (matchingIds.isEmpty) return const [];
    final ambiguousHasOther = _ambiguousEchoes.keys.any(
      (id) => !matchingIds.contains(id),
    );
    var usedAmbiguousProgress = false;
    final matches = <AcpPendingPromptEcho>[];
    for (final id in matchingIds) {
      final ambiguous = !usedAmbiguousProgress ? _ambiguousEchoes[id] : null;
      if (ambiguous != null) {
        usedAmbiguousProgress = true;
      }
      final active = ambiguous ?? _promptEchoes[id]!;
      matches.add(
        AcpPendingPromptEcho(
          localMessageId: id,
          index: active.index,
          textOffset: active.textOffset,
          remoteMessageId: active.remoteId,
          remoteMessageIdAuthoritative: active.remoteIdAuthoritative,
          fromAmbiguousOther: ambiguous != null && ambiguousHasOther,
        ),
      );
    }
    return matches;
  }

  /// Returns the local user message identifier bound to [remoteMessageId]
  /// when a live echo already matched it, or `null` otherwise.
  String? localUserMessageIdForEchoedRemoteId(String remoteMessageId) =>
      _echoedRemoteUserMessages[remoteMessageId]?.localMessageId;

  /// Approximate bytes currently retained by speculative and displaced user
  /// echo reconciliation caches (authoritative bindings release payloads).
  @visibleForTesting
  int get debugRetainedEchoCacheBytes => _retainedEchoCacheBytes();

  /// Associates a local prompt with its acknowledged [remoteMessageId] so
  /// pending echoes disambiguate immediately and any speculative prior
  /// bindings (including pre-acknowledgement edits) are reconciled.
  ///
  /// Returns a fresh [AcpTimeline] snapshot when reconciliation updated visible
  /// timeline entries or queued prompts, or `null` otherwise.
  AcpTimeline? correlatePromptRemoteMessageId(
    String localMessageId,
    String remoteMessageId,
  ) {
    if (remoteMessageId.isEmpty || remoteMessageId == localMessageId) {
      return null;
    }
    _rememberAuthoritativeLocalRemoteId(localMessageId, remoteMessageId);
    var timelineChanged = false;

    final displacedMatch = _displacedEchoes.remove(remoteMessageId);
    final bindingForR =
        displacedMatch?.binding ?? _echoedRemoteUserMessages[remoteMessageId];
    String? displacedRemoteId;
    _EchoedRemoteUserMessage? bindingForL;
    for (final MapEntry(:key, :value) in _echoedRemoteUserMessages.entries) {
      if (value.localMessageId == localMessageId && key != remoteMessageId) {
        if (!value.authoritative) {
          displacedRemoteId = key;
          bindingForL = value;
        }
        break;
      }
    }

    final stolenFromLocalId =
        (displacedMatch == null &&
            bindingForR != null &&
            bindingForR.localMessageId != localMessageId &&
            !bindingForR.authoritative)
        ? bindingForR.localMessageId
        : null;
    final claimingR = displacedMatch != null || stolenFromLocalId != null;

    if (displacedMatch == null &&
        bindingForR != null &&
        bindingForR.localMessageId == localMessageId) {
      bindingForR.markAuthoritative();
    }

    if (claimingR || displacedRemoteId != null) {
      var stolenPartial = displacedMatch?.partialEcho;
      if (stolenFromLocalId != null) {
        final existing = _promptEchoes[stolenFromLocalId];
        if (existing != null && existing.remoteId == remoteMessageId) {
          stolenPartial = _promptEchoes.remove(stolenFromLocalId);
        }
        _echoedRemoteUserMessages.remove(remoteMessageId);
      }

      _PromptEcho? displacedPartial;
      if (displacedRemoteId != null) {
        final existing = _promptEchoes[localMessageId];
        if (existing != null && existing.remoteId == displacedRemoteId) {
          displacedPartial = _promptEchoes.remove(localMessageId);
        }
        _echoedRemoteUserMessages.remove(displacedRemoteId);
        if (_pendingLocalUserMessageId == localMessageId &&
            _suppressedUserEchoMessageId == displacedRemoteId) {
          _suppressingUserEcho = false;
          _suppressedUserEchoMessageId = null;
        }
      }

      _PromptEcho? localUnusedPending;
      if (claimingR && bindingForR != null) {
        final prevPending = _promptEchoes.remove(localMessageId);
        if (prevPending != null &&
            prevPending.remoteId != null &&
            prevPending.remoteId != remoteMessageId &&
            prevPending.remoteId != displacedRemoteId &&
            !prevPending.remoteIdAuthoritative) {
          localUnusedPending = prevPending;
        }
        _ambiguousEchoes.remove(localMessageId);
        if (_ambiguousEchoes.length == 1 &&
            _promptEchoes.containsKey(_ambiguousEchoes.keys.single)) {
          _commitEcho(_ambiguousEchoes.entries.single);
          timelineChanged = true;
        }
        timelineChanged |= _attachEchoToLocal(
          localMessageId: localMessageId,
          remoteMessageId: remoteMessageId,
          binding: bindingForR,
          partialEcho: stolenPartial,
          authoritative: true,
        );
      } else if (displacedRemoteId != null && bindingForL != null) {
        final displacedOriginal = bindingForL.originalLocalContent;
        if (displacedOriginal != null) {
          if (bindingForL.editedContent != null) {
            timelineChanged |= _setLocalUserEntryContent(
              localMessageId,
              displacedOriginal,
            );
          }
          if (_hasLocalUserPrompt(localMessageId)) {
            _promptEchoes[localMessageId] = _PromptEcho(displacedOriginal)
              ..remoteId = remoteMessageId
              ..remoteIdAuthoritative = true;
          }
        }
      }

      if (stolenFromLocalId != null && bindingForR != null) {
        final stolenOriginal = bindingForR.originalLocalContent;
        final displacedOriginal = bindingForL?.originalLocalContent;
        if (displacedRemoteId != null &&
            bindingForL != null &&
            displacedOriginal != null &&
            stolenOriginal != null &&
            _canLocalAdoptRemote(
              stolenFromLocalId,
              displacedRemoteId,
              displacedOriginal,
              expectedContent: stolenOriginal,
            )) {
          timelineChanged |= _attachEchoToLocal(
            localMessageId: stolenFromLocalId,
            remoteMessageId: displacedRemoteId,
            binding: bindingForL,
            partialEcho: displacedPartial,
            authoritative:
                _authoritativeRemoteIdsByLocal[stolenFromLocalId] ==
                displacedRemoteId,
          );
          displacedRemoteId = null;
          bindingForL = null;
          displacedPartial = null;
        } else {
          if (bindingForR.editedContent != null && stolenOriginal != null) {
            timelineChanged |= _setLocalUserEntryContent(
              stolenFromLocalId,
              stolenOriginal,
            );
          }
          if (_pendingLocalUserMessageId == stolenFromLocalId &&
              _suppressedUserEchoMessageId == remoteMessageId) {
            _suppressingUserEcho = false;
            _suppressedUserEchoMessageId = null;
          }
          if (_hasLocalUserPrompt(stolenFromLocalId) &&
              stolenOriginal != null) {
            final stolenAuthId =
                _authoritativeRemoteIdsByLocal[stolenFromLocalId];
            if (localUnusedPending != null &&
                _contentBlocksEqual(
                  localUnusedPending.blocks,
                  stolenOriginal,
                ) &&
                (stolenAuthId == null ||
                    localUnusedPending.remoteId == stolenAuthId)) {
              _promptEchoes[stolenFromLocalId] = localUnusedPending;
            } else {
              _promptEchoes[stolenFromLocalId] = _PromptEcho(stolenOriginal)
                ..remoteId = stolenAuthId
                ..remoteIdAuthoritative = stolenAuthId != null;
            }
          }
        }
      }

      if (displacedRemoteId != null && bindingForL != null) {
        final displacedOriginal =
            bindingForL.originalLocalContent ?? displacedPartial?.blocks;
        if (displacedOriginal != null) {
          final recipient = _findPendingEchoRecipient(
            displacedRemoteId,
            displacedOriginal,
            excludingLocalId: localMessageId,
          );
          if (recipient != null) {
            _promptEchoes.remove(recipient);
            _ambiguousEchoes.remove(recipient);
            if (_ambiguousEchoes.length == 1 &&
                _promptEchoes.containsKey(_ambiguousEchoes.keys.single)) {
              _commitEcho(_ambiguousEchoes.entries.single);
              timelineChanged = true;
            }
            timelineChanged |= _attachEchoToLocal(
              localMessageId: recipient,
              remoteMessageId: displacedRemoteId,
              binding: bindingForL,
              partialEcho: displacedPartial,
              authoritative:
                  _authoritativeRemoteIdsByLocal[recipient] ==
                  displacedRemoteId,
            );
          } else {
            _rememberDisplacedEcho(
              displacedRemoteId,
              bindingForL,
              displacedPartial,
            );
          }
        }
      }
    }

    final pending = _promptEchoes[localMessageId];
    if (pending != null) {
      if (pending.remoteId == null ||
          pending.remoteId == localMessageId ||
          pending.remoteId == remoteMessageId) {
        pending
          ..remoteId = remoteMessageId
          ..remoteIdAuthoritative = true;
      } else if (!pending.remoteIdAuthoritative) {
        _promptEchoes[localMessageId] = _PromptEcho(pending.blocks)
          ..remoteId = remoteMessageId
          ..remoteIdAuthoritative = true;
      }
    }
    if (_ambiguousEchoes.isNotEmpty) {
      final ambiguous = _ambiguousEchoes[localMessageId];
      if (ambiguous == null) {
        if (_ambiguousEchoes.values.any(
          (echo) => echo.remoteId == remoteMessageId,
        )) {
          _ambiguousEchoes.clear();
        }
      } else if (ambiguous.remoteId == remoteMessageId) {
        ambiguous.remoteIdAuthoritative = true;
        _commitEcho(MapEntry(localMessageId, ambiguous));
        timelineChanged = true;
      } else if (ambiguous.remoteId != null) {
        _ambiguousEchoes.remove(localMessageId);
        if (_ambiguousEchoes.length == 1) {
          _commitEcho(_ambiguousEchoes.entries.single);
          timelineChanged = true;
        }
      }
    }
    if (timelineChanged) {
      _enforceLimits();
      return snapshot();
    }
    return null;
  }

  static bool _contentBlocksEqual(
    List<AcpContentBlock> a,
    List<AcpContentBlock> b,
  ) {
    if (a.length != b.length) return false;
    const equality = DeepCollectionEquality();
    for (var i = 0; i < a.length; i++) {
      if (!equality.equals(a[i].toJson(), b[i].toJson())) return false;
    }
    return true;
  }

  int _findLocalUserEntryIndex(String localMessageId) {
    for (var i = _entries.length - 1; i >= 0; i--) {
      final entry = _entries[i];
      if (entry is AcpMessageEntry &&
          entry.role == AcpMessageRole.user &&
          entry.messageId == localMessageId &&
          entry.parentToolCallId == null) {
        return i;
      }
    }
    return -1;
  }

  bool _hasLocalUserPrompt(String localMessageId) =>
      _queuedPrompts.containsKey(localMessageId) ||
      _findLocalUserEntryIndex(localMessageId) >= 0;

  bool _setLocalUserEntryContent(
    String localMessageId,
    List<AcpContentBlock> content,
  ) {
    final index = _findLocalUserEntryIndex(localMessageId);
    if (index < 0) return false;
    final entry = _entries[index] as AcpMessageEntry;
    final bounded = _boundedMessageEntry(
      AcpMessageEntry(
        role: entry.role,
        order: entry.order,
        messageId: entry.messageId,
        parentToolCallId: entry.parentToolCallId,
        queued: entry.queued,
        startedAt: entry.startedAt,
        content: content,
      ),
    );
    if (bounded.droppedSize == entry.droppedSize &&
        _contentBlocksEqual(bounded.content, entry.content)) {
      return false;
    }
    _replaceEntry(index, bounded);
    return true;
  }

  bool _canLocalAdoptRemote(
    String localMessageId,
    String remoteMessageId,
    List<AcpContentBlock> remoteOriginalContent, {
    required List<AcpContentBlock> expectedContent,
  }) {
    if (!_hasLocalUserPrompt(localMessageId)) return false;
    final authRemote = _authoritativeRemoteIdsByLocal[localMessageId];
    if (authRemote != null && authRemote != remoteMessageId) return false;
    return _contentBlocksEqual(remoteOriginalContent, expectedContent);
  }

  String? _findPendingEchoRecipient(
    String remoteMessageId,
    List<AcpContentBlock> remoteOriginalContent, {
    required String excludingLocalId,
  }) {
    for (final MapEntry(:key, :value) in _promptEchoes.entries) {
      if (key == excludingLocalId) continue;
      if (value.index > 0 || value.textOffset > 0) continue;
      if (value.remoteId != null && value.remoteId != remoteMessageId) {
        continue;
      }
      final authRemote = _authoritativeRemoteIdsByLocal[key];
      if (authRemote != null && authRemote != remoteMessageId) continue;
      if (_contentBlocksEqual(value.blocks, remoteOriginalContent)) {
        return key;
      }
    }
    return null;
  }

  bool _attachEchoToLocal({
    required String localMessageId,
    required String remoteMessageId,
    required _EchoedRemoteUserMessage binding,
    required _PromptEcho? partialEcho,
    required bool authoritative,
  }) {
    var changed = _promoteQueuedPromptIfPresent(localMessageId);
    final desiredContent = partialEcho == null
        ? (binding.editedContent ?? binding.originalLocalContent)
        : (binding.originalLocalContent ?? partialEcho.blocks);
    if (desiredContent != null) {
      changed |= _setLocalUserEntryContent(localMessageId, desiredContent);
    }
    if (partialEcho != null) {
      partialEcho
        ..remoteId = remoteMessageId
        ..remoteIdAuthoritative = authoritative;
      _promptEchoes[localMessageId] = partialEcho;
    }
    _rememberEchoedRemoteUserMessage(
      remoteMessageId,
      localMessageId,
      originalLocalContent: binding.originalLocalContent,
      authoritative: authoritative,
      editedContent: partialEcho == null ? binding.editedContent : null,
    );
    if (localMessageId == _pendingLocalUserMessageId) {
      if (partialEcho == null) {
        _clearPendingUserEcho();
      } else {
        _suppressingUserEcho = true;
        _suppressedUserEchoMessageId = remoteMessageId;
      }
    }
    return changed;
  }

  void _rememberAuthoritativeLocalRemoteId(
    String localMessageId,
    String remoteMessageId,
  ) {
    _authoritativeRemoteIdsByLocal.remove(localMessageId);
    while (_authoritativeRemoteIdsByLocal.length >=
        _kMaxEchoedRemoteUserMessageIds) {
      _authoritativeRemoteIdsByLocal.remove(
        _authoritativeRemoteIdsByLocal.keys.first,
      );
    }
    _authoritativeRemoteIdsByLocal[localMessageId] = remoteMessageId;
  }

  void _rememberDisplacedEcho(
    String remoteMessageId,
    _EchoedRemoteUserMessage binding,
    _PromptEcho? partialEcho,
  ) {
    _displacedEchoes.remove(remoteMessageId);
    if (binding.originalLocalContent == null && partialEcho == null) return;
    while (_displacedEchoes.length >= _kMaxDisplacedEchoes) {
      _displacedEchoes.remove(_displacedEchoes.keys.first);
    }
    _displacedEchoes[remoteMessageId] = _DisplacedRemoteUserEcho(
      binding: _EchoedRemoteUserMessage(
        localMessageId: '',
        originalLocalContent: binding.originalLocalContent,
        editedContent: binding.editedContent,
      ),
      partialEcho: partialEcho,
    );
    _enforceEchoCacheBudget();
  }

  void _rememberEchoedRemoteUserMessage(
    String remoteMessageId,
    String localMessageId, {
    List<AcpContentBlock>? originalLocalContent,
    bool authoritative = false,
    List<AcpContentBlock>? editedContent,
  }) {
    if (remoteMessageId.isEmpty || remoteMessageId == localMessageId) return;
    _displacedEchoes.remove(remoteMessageId);
    _echoedRemoteUserMessages.remove(remoteMessageId);
    while (_echoedRemoteUserMessages.length >=
        _kMaxEchoedRemoteUserMessageIds) {
      _echoedRemoteUserMessages.remove(_echoedRemoteUserMessages.keys.first);
    }
    _echoedRemoteUserMessages[remoteMessageId] = _EchoedRemoteUserMessage(
      localMessageId: localMessageId,
      originalLocalContent: originalLocalContent,
      authoritative: authoritative,
      editedContent: editedContent,
    );
    if (!authoritative) {
      _enforceEchoCacheBudget();
    }
  }

  int _retainedEchoCacheBytes() {
    var total = 0;
    for (final binding in _echoedRemoteUserMessages.values) {
      total += binding.retainedBytes;
    }
    for (final displaced in _displacedEchoes.values) {
      total += displaced.retainedBytes;
    }
    return total;
  }

  void _enforceEchoCacheBudget() {
    var total = _retainedEchoCacheBytes();
    if (total <= _limits.maxTotalBytes) return;
    while (_displacedEchoes.isNotEmpty && total > _limits.maxTotalBytes) {
      final oldestKey = _displacedEchoes.keys.first;
      total -= _displacedEchoes.remove(oldestKey)!.retainedBytes;
    }
    if (total <= _limits.maxTotalBytes) return;
    for (final binding in _echoedRemoteUserMessages.values) {
      if (total <= _limits.maxTotalBytes) break;
      final bytes = binding.retainedBytes;
      if (bytes == 0) continue;
      binding.releasePayloads();
      total -= bytes;
    }
  }

  void _forgetEchoedRemoteUserMessageIds(String localMessageId) {
    _echoedRemoteUserMessages.removeWhere(
      (_, binding) => binding.localMessageId == localMessageId,
    );
    _authoritativeRemoteIdsByLocal.remove(localMessageId);
  }

  void _rememberPromptEcho(String messageId, List<AcpContentBlock> content) {
    final echo = _PromptEcho(content);
    var bytes = _promptEchoes.values.fold(
      echo.bytes,
      (n, item) => n + item.bytes,
    );
    // An adapter may never echo. Bound matches to the same byte budget as
    // the transcript, allowing one oversized prompt to match its own echo.
    while (_promptEchoes.isNotEmpty && bytes > _limits.maxTotalBytes) {
      final oldest = _promptEchoes.keys.first;
      bytes -= _promptEchoes[oldest]!.bytes;
      _promptEchoes.remove(oldest);
      _ambiguousEchoes.remove(oldest);
    }
    _promptEchoes[messageId] = echo;
  }

  /// Stops matching echoes once the provider declines a steer.
  void forgetSteerEcho(String messageId) {
    _forgetSteerEcho(messageId, enforceLimits: true);
  }

  void _forgetSteerEcho(String messageId, {required bool enforceLimits}) {
    _promptEchoes.remove(messageId);
    if (_ambiguousEchoes.remove(messageId) != null &&
        _ambiguousEchoes.length == 1 &&
        _promptEchoes.containsKey(_ambiguousEchoes.keys.single)) {
      _commitEcho(_ambiguousEchoes.entries.single);
      if (enforceLimits) {
        _enforceLimits();
      }
    }
  }

  /// Places a waiting prompt after the output received before its delivery.
  ///
  /// When [content] is provided, the promoted timeline entry records that
  /// dispatched payload (for example, a prompt prepended with handoff context)
  /// instead of the raw queued blocks.
  AcpTimeline markLocalUserPromptSent(
    String messageId, {
    List<AcpContentBlock>? content,
  }) {
    if (_promoteQueuedPromptIfPresent(messageId, content: content)) {
      _enforceLimits();
    }
    return snapshot();
  }

  bool _promoteQueuedPromptIfPresent(
    String messageId, {
    List<AcpContentBlock>? content,
  }) {
    final queued = _queuedPrompts.remove(messageId);
    if (queued == null) return false;
    final sent = content == null
        ? AcpMessageEntry(
            role: queued.role,
            order: _nextOrder++,
            messageId: messageId,
            droppedSize: queued.droppedSize,
            startedAt: queued.startedAt,
            content: queued.content,
          )
        : _boundedMessageEntry(
            AcpMessageEntry(
              role: queued.role,
              order: _nextOrder++,
              messageId: messageId,
              startedAt: queued.startedAt,
              content: content,
            ),
          );
    _entries.add(sent);
    _totalBytes += approximateTimelineEntryBytes(sent);
    _openMessages.remove(null);
    return true;
  }

  /// Restores a local prompt back into the waiting queue if a live echo
  /// promoted it into the timeline before steering was declined.
  ///
  /// Returns `null` when [messageId] is still queued or not in the timeline.
  AcpTimeline? restoreQueuedUserPrompt(
    String messageId, {
    required List<String> queueOrder,
  }) {
    if (_queuedPrompts.containsKey(messageId)) return null;
    final index = _entries.indexWhere(
      (entry) =>
          entry is AcpMessageEntry &&
          entry.role == AcpMessageRole.user &&
          entry.messageId == messageId,
    );
    if (index < 0) return null;
    final entry = _entries.removeAt(index) as AcpMessageEntry;
    _totalBytes -= approximateTimelineEntryBytes(entry);
    _forgetEchoedRemoteUserMessageIds(messageId);
    _rebuildIndexes();
    final restored = AcpMessageEntry(
      role: entry.role,
      order: -1,
      messageId: messageId,
      queued: true,
      droppedSize: entry.droppedSize,
      startedAt: entry.startedAt,
      content: entry.content,
    );
    final existing = Map<String, AcpMessageEntry>.of(_queuedPrompts)
      ..[messageId] = restored;
    _queuedPrompts.clear();
    for (final id in queueOrder) {
      final item = existing.remove(id);
      if (item != null) _queuedPrompts[id] = item;
    }
    _queuedPrompts.addAll(existing);
    return snapshot();
  }

  /// Moves a queued local prompt to the front of the queue so it dispatches
  /// next. Returns `null` when [messageId] is not queued or is already first.
  AcpTimeline? promoteQueuedUserPrompt(String messageId) {
    final target = _queuedPrompts[messageId];
    if (target == null || _queuedPrompts.keys.first == messageId) return null;
    final rest = Map<String, AcpMessageEntry>.of(_queuedPrompts)
      ..remove(messageId);
    _queuedPrompts
      ..clear()
      ..[messageId] = target
      ..addAll(rest);
    return snapshot();
  }

  /// Replaces the content of a queued local prompt in-place, preserving its
  /// queue order. Returns `null` when [messageId] is no longer queued.
  AcpTimeline? replaceQueuedUserPrompt(
    String messageId,
    List<AcpContentBlock> content,
  ) {
    final existing = _queuedPrompts[messageId];
    if (existing == null) return null;
    _queuedPrompts[messageId] = _boundedMessageEntry(
      AcpMessageEntry(
        role: existing.role,
        order: existing.order,
        messageId: messageId,
        queued: true,
        startedAt: existing.startedAt,
        content: content,
      ),
    );
    return snapshot();
  }

  /// Removes the optimistic prompt identified by [messageId] after submission
  /// fails, preserving any unrelated streamed entries.
  AcpTimeline removeLocalUserPrompt(String messageId) {
    _queuedPrompts.remove(messageId);
    final index = _entries.indexWhere(
      (entry) =>
          entry is AcpMessageEntry &&
          entry.role == AcpMessageRole.user &&
          entry.messageId == messageId,
    );
    if (index >= 0) {
      _totalBytes -= approximateTimelineEntryBytes(_entries.removeAt(index));
      _rebuildIndexes();
    }
    forgetSteerEcho(messageId);
    _forgetEchoedRemoteUserMessageIds(messageId);
    if (_pendingLocalUserMessageId == messageId) {
      _clearPendingUserEcho();
    }
    return snapshot();
  }

  /// Applies [update], returning an immutable snapshot when the timeline
  /// changed, or `null` when [update] does not affect the timeline.
  ///
  /// A caller accumulating an unpublished replay can set [createSnapshot] to
  /// false and call [snapshot] once at its publication boundary. This avoids
  /// copying the growing bounded entry list for every historical wire chunk.
  /// Set [recordTimestamps] to false during history replay so historical tool
  /// calls do not receive synthetic live durations.
  AcpTimeline? apply(
    AcpSessionUpdate update, {
    bool createSnapshot = true,
    String? childSessionId,
    bool? recordTimestamps,
  }) {
    if (childSessionId == null &&
        update is AcpStateUpdate &&
        update.state == AcpSessionExecutionState.idle &&
        !acpMetaIsSubagentTurn(update.meta)) {
      final settled = _settleReplayEcho();
      _turnStartOrder = _nextOrder;
      return settled && createSnapshot ? snapshot() : null;
    }
    switch (update) {
      case AcpContentChunkUpdate():
        _applyContentChunk(
          update,
          childSessionId,
          live: recordTimestamps ?? _recordTimestamps,
        );
        _enforceLimits();
        return createSnapshot ? snapshot() : null;
      case AcpMessageUpdate():
        _applyMessageUpsert(
          update,
          childSessionId,
          live: recordTimestamps ?? _recordTimestamps,
        );
        _enforceLimits();
        return createSnapshot ? snapshot() : null;
      case AcpToolCallUpdate():
        _applyToolCall(
          update,
          child: childSessionId,
          timestamp: (recordTimestamps ?? _recordTimestamps) ? _clock() : null,
        );
        _enforceLimits();
        return createSnapshot ? snapshot() : null;
      case AcpToolCallContentChunkUpdate():
        _applyToolCallContentChunk(
          update,
          child: childSessionId,
          timestamp: (recordTimestamps ?? _recordTimestamps) ? _clock() : null,
        );
        _enforceLimits();
        return createSnapshot ? snapshot() : null;
      case AcpTerminalUpdate():
        _applyTerminalUpdate(update, child: childSessionId);
        _enforceLimits();
        return createSnapshot ? snapshot() : null;
      case AcpTerminalOutputChunkUpdate():
        _applyTerminalOutputChunk(update, child: childSessionId);
        _enforceLimits();
        return createSnapshot ? snapshot() : null;
      case AcpActivityUpdate():
        _applyActivity(update, childSessionId);
        _enforceLimits();
        return createSnapshot ? snapshot() : null;
      case AcpPlanUpdate(:final entries) when childSessionId != null:
        _applyActivity(
          AcpActivityUpdate({
            'sessionUpdate': 'legacy_plan',
            'plan': {
              'type': 'items',
              'entries': [
                for (final item in entries)
                  {
                    'content': item.content,
                    'priority': item.priority.value,
                    'status': item.status.value,
                  },
              ],
            },
          }),
          childSessionId,
        );
        _enforceLimits();
        return createSnapshot ? snapshot() : null;
      // Cursors belong to the session that announced them; a child's ids
      // mean nothing on the root timeline.
      case final AcpCursorUpdate cursor when childSessionId == null:
        if (!_cursors.apply(cursor)) return null;
        return createSnapshot ? snapshot() : null;
      case AcpSessionRewoundUpdate(:final cursorId) when childSessionId == null:
        _rewinds++;
        if (!_rewindTo(cursorId)) return null;
        return createSnapshot ? snapshot() : null;
      // Root v1 plans live on AcpSessionState.plan rather than as timeline
      // entries, so apply() still returns null, while recording their update
      // sequence against the shared activity counter so newer v2 plan_update
      // records and v1 plans stay strictly ordered.
      case AcpPlanUpdate():
        _legacyPlanUpdateSequence = ++_nextActivityUpdateSequence;
        return null;
      // Session-scoped updates are normalized on the session state, not here.
      case AcpNoticeUpdate():
      case AcpAvailableCommandsUpdate():
      case AcpCurrentModeUpdate():
      case AcpCurrentModelUpdate():
      case AcpConfigOptionsUpdate():
      case AcpSessionInfoUpdate():
      case AcpUsageUpdate():
      case AcpPromptSuggestionsUpdate():
      case AcpCursorUpdate():
      case AcpSessionRewoundUpdate():
      case AcpStateUpdate():
      case AcpReplayCompleteUpdate():
      case AcpUnknownSessionUpdate():
        return null;
    }
  }

  /// Applies a proxied `monkeyssh/mcp_ui/tool_event` notification, correlating
  /// it into an existing matching [AcpToolCallEntry] or synthesizing a
  /// placeholder `mcp-ui-<eventId>` [AcpToolCallEntry] when no ACP tool call
  /// matches yet.
  ///
  /// Returns an immutable snapshot when the timeline changed, or `null` when
  /// [event] carried no actionable MCP UI resource and matched no prior event.
  AcpTimeline? applyMcpUiToolEvent(
    McpUiToolEvent event, {
    bool createSnapshot = true,
  }) {
    final incomingAttachment = attachmentFromMcpUiToolEvent(event);
    final syntheticId = '$kAcpSyntheticMcpUiToolCallPrefix${event.eventId}';

    // 1. Update an entry already bound to this eventId (either correlated onto
    // a real tool call or previously synthesized as `mcp-ui-<eventId>`).
    for (var i = _entries.length - 1; i >= 0; i--) {
      final entry = _entries[i];
      if (entry is! AcpToolCallEntry) continue;
      final existingAttachmentIndex = entry.mcpUiAttachments.indexWhere(
        (attachment) => attachment.id == event.eventId,
      );
      if (existingAttachmentIndex < 0 && entry.toolCallId != syntheticId) {
        continue;
      }
      final updatedAttachments = List<McpUiAttachment>.of(
        entry.mcpUiAttachments,
      );
      if (existingAttachmentIndex >= 0) {
        updatedAttachments[existingAttachmentIndex] = _mergeEventIntoAttachment(
          updatedAttachments[existingAttachmentIndex],
          event,
          incomingAttachment,
        );
      } else if (incomingAttachment != null) {
        updatedAttachments.add(incomingAttachment);
      }
      final nextEntry = entry.isSyntheticMcpUi
          ? entry.withMcpUiAttachments(
              updatedAttachments,
              status: _mcpUiStatusForEvent(event),
              rawInput: event.arguments ?? entry.rawInput,
              rawOutput:
                  event.result ??
                  (event.error != null
                      ? <String, Object?>{'error': event.error}
                      : entry.rawOutput),
            )
          : entry.withMcpUiAttachments(updatedAttachments);
      _replaceEntry(i, nextEntry);
      _enforceLimits();
      return createSnapshot ? snapshot() : null;
    }

    if (incomingAttachment == null) {
      return null;
    }

    // 2. Correlate onto a recent real ACP tool call matching the MCP tool name
    // (and arguments when both are known).
    final matchIndex = _findMatchingToolCallIndex(event);
    if (matchIndex != null) {
      final existing = _entries[matchIndex] as AcpToolCallEntry;
      final merged = _mergeProxyAttachmentIntoList(
        existing.mcpUiAttachments,
        incomingAttachment,
      );
      _replaceEntry(matchIndex, existing.withMcpUiAttachments(merged));
      _enforceLimits();
      return createSnapshot ? snapshot() : null;
    }

    // 3. No matching ACP tool call yet: create a synthetic tool-call entry that
    // can be absorbed later if the real ACP `tool_call` arrives right after.
    _clearPendingUserEcho();
    final order = _nextOrder++;
    final entry = _boundedToolCall(
      AcpToolCallEntry(
        toolCallId: syntheticId,
        order: order,
        title: event.toolName,
        name: event.toolName,
        toolKind: AcpToolKind.other,
        status: _mcpUiStatusForEvent(event),
        rawInput: event.arguments,
        rawOutput:
            event.result ??
            (event.error != null
                ? <String, Object?>{'error': event.error}
                : null),
        mcpUiAttachments: <McpUiAttachment>[incomingAttachment],
      ),
    );
    _toolCallPositions[syntheticId] = _dropped + _entries.length;
    _totalBytes += approximateTimelineEntryBytes(entry);
    _entries.add(entry);
    _openMessages.remove(null);
    _enforceLimits();
    return createSnapshot ? snapshot() : null;
  }

  /// Returns an immutable snapshot of the current timeline.
  AcpTimeline snapshot() => AcpTimeline(
    rewinds: _rewinds,
    entries: _entries,
    queuedPrompts: _queuedPrompts.values,
    overflowed: _overflowed,
    source: _source,
    cursors: _cursors.snapshot(),
    userMessageAliases: _cursors.snapshot().isEmpty
        ? const {}
        : _userMessageAliases(),
    childLabels: _childLabels,
    childRuntimes: _childRuntimes,
    terminals: {
      for (final MapEntry(:key, :value) in _terminals.entries)
        key: value.snapshot(),
    },
    legacyPlanUpdateSequence: _legacyPlanUpdateSequence,
  );

  Map<String, String> _userMessageAliases() => {
    for (final MapEntry(:key, :value) in _echoedRemoteUserMessages.entries)
      key: value.localMessageId,
    for (final MapEntry(:key, :value) in _authoritativeRemoteIdsByLocal.entries)
      value: key,
  };

  /// Whether a rewind to [cursorId] can tell which entries to remove: the
  /// agent announced the cursor, and its anchor is on this timeline.
  bool canPlaceCursor(String cursorId) {
    final anchor = _cursors.snapshot()[cursorId]?.anchor;
    return anchor != null &&
        AcpCursorPlacement(
              _entries,
              userMessageAliases: _userMessageAliases(),
            ).indexOf(anchor) !=
            null;
  }

  /// Removes what follows [cursorId], as `session_rewound` reports it, and
  /// the cursors that went with it. Returns whether the cursor had a place.
  ///
  /// Output of a subagent that the remaining history started stays with it,
  /// and so does the plan, which is not part of the history. Prompts still
  /// waiting in the queue were never part of it either.
  bool _rewindTo(String cursorId) {
    final anchor = _cursors.snapshot()[cursorId]?.anchor;
    if (anchor == null) return false;
    final aliases = _userMessageAliases();
    final entries = List<AcpTimelineEntry>.of(_entries);
    final before = AcpCursorPlacement(entries, userMessageAliases: aliases);
    final cut = before.cutFor(anchor);
    if (cut == null) return false;

    final keptTools = <String>{};
    final keptChildren = <String>{};
    bool ownerKept(String? parent) {
      if (parent == null) return false;
      final child = acpChildSessionId(parent);
      return child == null
          ? keptTools.contains(parent)
          : keptChildren.contains(child);
    }

    final removedMessages = <String>[];
    _entries.clear();
    for (var i = 0; i < entries.length; i++) {
      final entry = entries[i];
      final keep =
          i < cut ||
          switch (entry) {
            AcpMessageEntry(:final parentToolCallId) ||
            AcpToolCallEntry(:final parentToolCallId) ||
            AcpQuestionResponseEntry(
              :final parentToolCallId,
            ) => ownerKept(parentToolCallId),
            AcpActivityRecord(:final scope, :final kind) =>
              scope == null ? kind == 'plan' : keptChildren.contains(scope),
            AcpModelChangeEntry() => false,
          };
      if (keep) {
        _entries.add(entry);
        if (entry is AcpToolCallEntry) keptTools.add(entry.toolCallId);
        if (entry is AcpActivityRecord && entry.kind == 'child') {
          keptChildren.add(entry.id);
        }
        continue;
      }
      _totalBytes -= approximateTimelineEntryBytes(entry);
      if (entry is AcpMessageEntry) {
        if (entry.messageId case final id?) removedMessages.add(id);
      } else if (entry is AcpActivityRecord && entry.kind == 'child') {
        _markChildEvicted(entry.id);
      }
    }
    _openMessages.remove(null);
    _rebuildIndexes();
    for (final id in removedMessages) {
      _forgetSteerEcho(id, enforceLimits: false);
      _forgetEchoedRemoteUserMessageIds(id);
    }
    _clearPendingUserEcho();
    _ambiguousReplayEcho = null;
    _turnStartOrder = _nextOrder;

    final after = AcpCursorPlacement(_entries, userMessageAliases: aliases);
    _cursors.removeWhere((cursor) {
      if (cursor.cursorId == cursorId) return true;
      final anchor = cursor.anchor;
      return anchor != null &&
          before.indexOf(anchor) != null &&
          after.indexOf(anchor) == null;
    });
    return true;
  }

  /// Whether a rewind to [cursorId] leaves a part of the conversation here: it
  /// has a place, and something comes before that.
  bool keepsSomeBefore(String cursorId) => _entriesBefore(cursorId).any(
    (entry) =>
        (entry is AcpMessageEntry || entry is AcpToolCallEntry) &&
        acpTimelineEntryOwner(entry) == null,
  );

  /// The subagents that are here from before [cursorId], if that has a place. A
  /// rewind to it leaves them.
  Set<String> childrenBefore(String cursorId) => {
    for (final entry in _entriesBefore(cursorId))
      if (entry is AcpActivityRecord && entry.kind == 'child') entry.id,
  };

  Iterable<AcpTimelineEntry> _entriesBefore(String cursorId) {
    final anchor = _cursors.snapshot()[cursorId]?.anchor;
    if (anchor == null) return const [];
    final cut = AcpCursorPlacement(
      _entries,
      userMessageAliases: _userMessageAliases(),
    ).cutFor(anchor);
    return _entries.take(cut ?? 0);
  }

  /// Makes room for what a rewind left of the conversation, when all that is
  /// here came after the place it went back to. That was removed, and stays
  /// only until [takeRewound] puts the rest in its place. What is added from
  /// now on came after the rewind.
  ///
  /// Returns the order for the first entry of the rest.
  int awaitRewound() {
    final order = _nextOrder;
    _nextOrder += _maxRewoundEntries;
    _rewoundOrder = _nextOrder;
    _openMessages.remove(null);
    _openAtRewind
      ..clear()
      ..addAll({
        for (final (:position, :order, plain: _) in _openMessages.values)
          order: acpTimelineEntryIdentity(_entries[position - _dropped]),
      });
    _clearPendingUserEcho();
    _ambiguousReplayEcho = null;
    _turnStartOrder = _nextOrder;
    _cursors.replaceWith(const AcpSessionCursors.empty());
    return order;
  }

  /// More than a page of a conversation has.
  static const _maxRewoundEntries = 1 << 20;

  /// Whether [entry] is a message of the main conversation from before the
  /// rewind that [takeRewound] is awaited for. It gets nothing any more: the
  /// agent can use the ID of a message that it removed again.
  bool _wasRewound(AcpTimelineEntry entry) =>
      entry is AcpMessageEntry &&
      entry.order < (_rewoundOrder ?? entry.order) &&
      acpTimelineEntryOwner(entry) == null;

  /// Puts [earlier], the end of the conversation as a rewind left it, in place
  /// of what was here at [awaitRewound].
  ///
  /// The plan stays, which is no part of the conversation, and so does what is
  /// here of the subagents that are left. Those are [children] and the ones
  /// that [earlier] has something of. What came since of one that the rewind
  /// removed goes with it.
  void takeRewound(AcpTimeline earlier, {Set<String> children = const {}}) {
    final rewoundOrder = _rewoundOrder ?? _nextOrder;
    _rewoundOrder = null;
    final entries = [...earlier.entries];
    final places = {
      for (final (place, entry) in entries.indexed)
        ?acpTimelineEntryIdentity(entry): place,
    };
    // The tool calls and subagents whose parts stay, and those whose parts go.
    final left = {
      for (final child in children) acpChildGroup(child),
      for (final entry in entries) ...{
        ?_groupLedBy(entry),
        ?acpTimelineEntryOwner(entry),
      },
    };
    final gone = <String>{};
    final before = <AcpTimelineEntry>[];
    final removed = <AcpTimelineEntry>[];
    bool isPrompt(AcpTimelineEntry entry) =>
        entry is AcpMessageEntry &&
        entry.role == AcpMessageRole.user &&
        acpTimelineEntryOwner(entry) == null;
    var lastPrompt = entries.lastIndexWhere(isPrompt);
    for (final entry in _entries) {
      final owner = acpTimelineEntryOwner(entry);
      final group = _groupLedBy(entry);
      final isSince = entry.order >= rewoundOrder;
      final isOwnMessage = entry is AcpMessageEntry && owner == null;
      final place = switch (entry) {
        // One without an ID is new, whatever it says.
        AcpMessageEntry(:final messageId)
            when isSince && (messageId ?? '').isEmpty =>
          null,
        _ =>
          places[_openAtRewind[entry.order] ?? acpTimelineEntryIdentity(entry)],
      };
      if (isSince ? gone.contains(owner) : isOwnMessage) {
        removed.add(entry);
        if (group != null) gone.add(group);
        continue;
      }
      if (place != null && (!isOwnMessage || place >= lastPrompt)) {
        // It began before the rewind, and can have gone on since.
        final order = entries[place].order;
        entries[place] = acpTimelineEntryContinued(
          entries[place],
          entry,
          order: order,
        );
        _openMessages.updateAll(
          (_, open) => open.order == entry.order
              ? (position: open.position, order: order, plain: open.plain)
              : open,
        );
      } else if (isSince) {
        if (isPrompt(entry)) lastPrompt = entries.length;
        entries.add(entry);
      } else if (left.contains(owner) ||
          entry is AcpActivityRecord &&
              (left.contains(group) ||
                  entry.scope == null && entry.kind == 'plan')) {
        before.add(entry);
      } else {
        // What came between a tool call from before [earlier] and that is not
        // here, so the tool call cannot be either.
        removed.add(entry);
        if (group != null && !left.contains(group)) gone.add(group);
        continue;
      }
      if (group != null) left.add(group);
    }
    _openAtRewind.clear();
    entries.insertAll(0, before);
    _entries
      ..clear()
      ..addAll(entries);
    _totalBytes = entries.fold(
      0,
      (bytes, entry) => bytes + approximateTimelineEntryBytes(entry),
    );
    for (final entry in entries.whereType<AcpActivityRecord>()) {
      _nextActivityUpdateSequence = math.max(
        _nextActivityUpdateSequence,
        entry.updateSequence,
      );
      if (entry.kind == 'child') _evictedChildren.remove(entry.id);
    }
    _rebuildIndexes();
    for (final entry in removed) {
      if (entry is AcpMessageEntry) {
        if (entry.messageId case final id?) {
          _forgetSteerEcho(id, enforceLimits: false);
          _forgetEchoedRemoteUserMessageIds(id);
        }
      } else if (entry is AcpActivityRecord &&
          entry.kind == 'child' &&
          !left.contains(acpChildGroup(entry.id))) {
        _markChildEvicted(entry.id);
      }
    }
    earlier.childLabels.forEach(
      (child, label) => _childLabels.putIfAbsent(child, () => label),
    );
    earlier.childRuntimes.forEach(
      (child, runtime) => _childRuntimes.putIfAbsent(child, () => runtime),
    );
    _takeRewoundTerminals(earlier.terminals, rewoundOrder: rewoundOrder);
    _cursors.replaceWith(
      joinAcpSessionCursors([earlier.cursors, _cursors.snapshot()]),
    );
    _overflowed = earlier.overflowed;
    _rewinds++;
    _enforceLimits();
  }

  /// Puts the terminals of what a rewind left, [earlier], between those from
  /// before the rewind and those from [rewoundOrder] on. One that is here too
  /// can have started here with what came since.
  void _takeRewoundTerminals(
    Map<String, AcpDisplayTerminal> earlier, {
    required int rewoundOrder,
  }) {
    if (earlier.isEmpty) return;
    final here = Map.of(_terminals);
    _terminals.clear();
    void keep({required bool since}) => here.forEach((key, terminal) {
      if (!earlier.containsKey(key) &&
          (terminal.order >= rewoundOrder) == since) {
        _terminals[key] = terminal;
      }
    });
    keep(since: false);
    earlier.forEach((key, terminal) {
      final later = here[key];
      _terminals[key] = _MutableDisplayTerminal.of(
        later == null ? terminal : terminal.continuedBy(later.snapshot()),
      );
    });
    keep(since: true);
    while (_terminals.length > _kMaxRetainedTerminals) {
      _terminals.remove(_terminals.keys.first);
    }
    for (final (index, entry) in _entries.indexed.toList()) {
      if (entry is! AcpToolCallEntry) continue;
      final synced = _syncToolCallTerminals(
        entry,
        child: acpChildSessionId(entry.parentToolCallId),
      );
      if (!identical(synced, entry)) _replaceEntry(index, synced);
    }
  }

  /// Keeps replies sent during a load whose replay we did not adopt.
  void retainQuestionResponsesFrom(AcpTimelineBuilder loading) {
    for (final entry
        in loading._entries.whereType<AcpQuestionResponseEntry>()) {
      appendQuestionResponse(
        entry.answers,
        childSessionId: acpChildSessionId(entry.parentToolCallId),
        toolCallId: entry.toolCallId,
        parentToolCallId: entry.parentToolCallId,
        sentAt: entry.sentAt,
      );
    }
  }

  /// Retains the visible conversation when a replacement provider resumes
  /// without replaying history. No old permissions, queued prompts, tool
  /// controls, routing state or in-progress message bindings are transferred.
  void retainConversationIfEmpty(AcpTimelineBuilder previous) {
    if (_entries.isNotEmpty) return;
    for (final entry in previous._entries) {
      if (entry is! AcpMessageEntry && entry is! AcpQuestionResponseEntry) {
        continue;
      }
      _entries.add(entry);
      _totalBytes += approximateTimelineEntryBytes(entry);
      _nextOrder = math.max(_nextOrder, entry.order + 1);
    }
    _overflowed = _overflowed || previous._overflowed;
    _turnStartOrder = _nextOrder;
    _enforceLimits();
  }

  /// Carries unsent local prompts into a replacement history after a reload.
  /// Their identifiers remain valid for dispatch and failed-send rollback.
  void retainPendingPromptsFrom(
    AcpTimelineBuilder previous, {
    required Set<String> pendingMessageIds,
  }) {
    _nextLocalUserMessageId = math.max(
      _nextLocalUserMessageId,
      previous._nextLocalUserMessageId,
    );
    for (final id in pendingMessageIds) {
      final queued = previous._queuedPrompts[id];
      if (queued != null) _queuedPrompts[id] = queued;
    }
  }

  /// Whether the user message [messageId] is here.
  bool hasUserMessage(String messageId) => _entries.any(
    (entry) =>
        entry is AcpMessageEntry &&
        entry.role == AcpMessageRole.user &&
        entry.messageId == messageId,
  );

  /// Whether [update] can be the agent echoing a prompt that is here, or a part
  /// of it: one sent from here, or one that a replay brought before its echo.
  bool awaitsEcho(AcpSessionUpdate update) {
    if (_promptEchoes.isNotEmpty) return true;
    final last = _entries.lastIndexWhere((entry) => !_childOutput(entry));
    if (last < 0) return false;
    // What has come of the echo so far is a row of its own after the prompt.
    final echo = switch (_entries[last]) {
      final AcpMessageEntry entry
          when entry.role == AcpMessageRole.user &&
              entry.startedAt != null &&
              entry.order > _reconciledThroughOrder &&
              !entry.isLocalPrompt =>
        entry,
      _ => null,
    };
    final parts = _promptParts([
      ...switch (update) {
        AcpContentChunkUpdate(:final content) => [...?echo?.content, content],
        AcpMessageUpdate(:final content) => content,
        _ => const [],
      },
    ]).toList();
    return _replayedInputsBefore(echo == null ? last + 1 : last).any((index) {
      final input = _entries[index] as AcpMessageEntry;
      _PromptEcho? match = _PromptEcho(_promptParts(input.content).toList());
      for (final part in parts) {
        match = match?.advance(part, null);
      }
      return match != null;
    });
  }

  /// Whether tool call [id] is here and has ended.
  bool hasFinishedToolCall(String id) {
    final index = _toolCallIndex(id);
    if (index == null) return false;
    final entry = _entries[index];
    return entry is AcpToolCallEntry && _isTerminalToolStatus(entry.status);
  }

  /// Restores outstanding permission tools absent from loaded history.
  /// Replayed tools already inherited their defaults before applying updates.
  void retainPendingToolCalls(Set<String> pendingToolCallIds) {
    for (final id in pendingToolCallIds) {
      if (_toolCallPositions.containsKey(id) ||
          !_toolCallDefaults.containsKey(id)) {
        continue;
      }
      _applyToolCall(AcpToolCallUpdate(toolCallId: id, isInitial: true));
    }
    _toolCallDefaults.clear();
    _enforceLimits();
  }

  AcpToolCallEntry _newToolCall(String id, int order) {
    final defaults = _toolCallDefaults[id];
    return AcpToolCallEntry._(
      toolCallId: id,
      order: order,
      title: defaults?.title,
      name: defaults?.name,
      reason: defaults?.reason,
      toolKind: defaults?.toolKind,
      status: defaults?.status,
      content: defaults?.content ?? const [],
      hasWholeContent: defaults?.hasWholeContent ?? false,
      contentTruncated: defaults?.contentTruncated ?? false,
      hasUnlistedDiffs: defaults?.hasUnlistedDiffs ?? false,
      imageState: defaults?._imageState ?? _emptyToolImageState,
      locations: defaults?.locations ?? const [],
      rawInput: defaults?.rawInput,
      rawOutput: defaults?.rawOutput,
      canCancel: defaults?.canCancel ?? false,
      hasCapabilities: defaults?.hasCapabilities ?? false,
      parentToolCallId: defaults?.parentToolCallId,
      isSubagent: defaults?.isSubagent ?? false,
      meta: defaults?.meta ?? const <String, Object?>{},
      mcpUiAttachments: defaults?.mcpUiAttachments ?? const <McpUiAttachment>[],
      startedAt: defaults?.startedAt,
      updatedAt: defaults?.updatedAt,
      completedAt: defaults?.completedAt,
      streamUpdateCount: defaults?.streamUpdateCount ?? 0,
      streamedTerminalOutput: defaults?.streamedTerminalOutput,
      streamedTerminalOutputTruncated:
          defaults?.streamedTerminalOutputTruncated ?? false,
      streamedTerminalId: defaults?.streamedTerminalId,
      streamedTerminalCwd: defaults?.streamedTerminalCwd,
      streamedTerminalExitCode: defaults?.streamedTerminalExitCode,
      streamedTerminalSignal: defaults?.streamedTerminalSignal,
    );
  }

  void _applyContentChunk(
    AcpContentChunkUpdate update,
    String? child, {
    required bool live,
  }) {
    final role = _roleFor(update.kind);
    if (role == null) return;
    final messageId = update.messageId;
    var parentToolCallId = child == null
        ? acpMetaParentToolCallId(update.meta)
        : acpChildGroup(child);
    final isSubagentTurn = child != null || acpMetaIsSubagentTurn(update.meta);
    final block = update.content;
    if (!isSubagentTurn &&
        role == AcpMessageRole.user &&
        _consumePromptEcho(block, messageId)) {
      return;
    }
    if (child == null &&
        !isSubagentTurn &&
        role == AcpMessageRole.user &&
        _shouldSuppressUserEcho(messageId)) {
      return;
    }
    if (!isSubagentTurn && role != AcpMessageRole.user) {
      _clearPendingUserEcho();
    }

    // Append to the currently open message when the role matches and either
    // both message IDs are absent (a single unlabeled streaming message) or
    // the IDs are identical.
    final tail = _openMessages[child];
    if (tail != null) {
      final index = tail.position - _dropped;
      final open = _entries[index];
      if (open is AcpMessageEntry &&
          open.role == role &&
          open.messageId == messageId &&
          ((messageId != null &&
                  parentToolCallId == null &&
                  acpChildSessionId(open.parentToolCallId) == null) ||
              open.parentToolCallId == parentToolCallId)) {
        final coalesce =
            tail.plain && update.meta.isEmpty && update.extensions.isEmpty ||
            _lastChunkOrder == tail.order &&
                (identical(update.meta, _openTailMeta) ||
                    const DeepCollectionEquality().equals(
                      update.meta,
                      _openTailMeta,
                    )) &&
                (identical(update.extensions, _openTailExtensions) ||
                    const DeepCollectionEquality().equals(
                      update.extensions,
                      _openTailExtensions,
                    ));
        _replaceEntry(
          index,
          open.appendContent(
            block,
            maxCoalescedTextChars: coalesce ? _maxCoalescedTextChars : 0,
          ),
        );
        _rememberOpenTail(child, index, update);
        return;
      }
    }

    // Otherwise reuse the most recent same-role entry that shares a non-null
    // message ID. Root replies can reuse an ID across a delivered steer,
    // but a Claude subagent continuation may omit its original parent.
    if (messageId != null) {
      var crossedLocalPrompt = false;
      Set<String?>? answered;
      for (var i = _entries.length - 1; i >= 0; i--) {
        final entry = _entries[i];
        if (entry is AcpQuestionResponseEntry) {
          (answered ??= {}).add(entry.parentToolCallId);
        }
        if (entry is AcpMessageEntry && entry.isLocalPrompt) {
          crossedLocalPrompt = true;
        }
        if (_wasRewound(entry)) continue;
        if (entry is AcpMessageEntry &&
            entry.role == role &&
            entry.messageId == messageId &&
            (entry.parentToolCallId == parentToolCallId ||
                (parentToolCallId == null &&
                    acpChildSessionId(entry.parentToolCallId) == null))) {
          if (crossedLocalPrompt && entry.parentToolCallId == null) break;
          if (answered?.contains(entry.parentToolCallId) ?? false) {
            // The continuation still belongs to the same legacy subagent
            // when it omits its parent after the user's answer.
            parentToolCallId = entry.parentToolCallId;
            break;
          }
          _replaceEntry(i, entry.appendContent(block));
          _rememberOpenTail(child, i, update);
          return;
        }
      }
    }

    if (!isSubagentTurn) _settleReplayEcho();
    final entry = _boundedMessageEntry(
      AcpMessageEntry(
        role: role,
        order: _nextOrder++,
        messageId: messageId,
        parentToolCallId: parentToolCallId,
        startedAt: live ? _clock() : null,
        content: [block],
      ),
    );
    _totalBytes += approximateTimelineEntryBytes(entry);
    _entries.add(entry);
    _rememberOpenTail(child, _entries.length - 1, update);
  }

  void _applyActivity(AcpActivityUpdate update, String? scope) {
    final wire = update.fields;
    final plan = AcpJson.objectField(wire, 'plan');
    final (kind, id) = switch (update.kind) {
      'legacy_plan' => ('legacyPlan', 'checklist'),
      'plan_update' => (
        'plan',
        plan == null ? null : AcpJson.identifier(plan, 'planId'),
      ),
      'plan_removed' => ('plan', AcpJson.identifier(wire, 'planId')),
      'subagent_update' => ('child', AcpJson.identifier(wire, 'sessionId')),
      'compaction_update' || 'compaction_summary_chunk' => (
        'compaction',
        AcpJson.identifier(wire, 'compactionId'),
      ),
      _ => ('message', AcpJson.identifier(wire, 'messageId')),
    };
    if (id == null || id.isEmpty) return;
    if (kind == 'child') {
      if (AcpJson.objectField(wire, 'state')?['state'] == 'idle') {
        _openMessages.remove(id);
      }
      _rememberChildLabel(id, wire);
      _rememberChildRuntime(id, wire, scope: scope);
    }
    final index = _entries.indexWhere(
      (entry) =>
          entry is AcpActivityRecord &&
          entry.scope == scope &&
          entry.kind == kind &&
          entry.id == id,
    );
    final previous = index < 0 ? null : _entries[index] as AcpActivityRecord;
    if (kind == 'child' && previous == null && _evictedChildren.contains(id)) {
      // A follow-up patch (such as end-of-load or current-state status) for a
      // child whose launch record was already trimmed updates `_childLabels`
      // without appending a nameless duplicate row at the end of the chat.
      return;
    }
    if (update.kind == 'plan_removed') {
      if (index >= 0) {
        _totalBytes -= approximateTimelineEntryBytes(_entries.removeAt(index));
        _rebuildIndexes();
      }
      return;
    }
    final order = previous?.order ?? _nextOrder++;
    var body =
        previous?.body ??
        AcpMessageEntry(role: AcpMessageRole.agent, order: order);
    final fields = <String, Object?>{...?previous?.fields};
    var revision = previous?.contentRevision ?? 0;
    if (plan != null) {
      fields.clear();
      fields['type'] = plan['type'];
      if (plan['path'] case final String path) fields['path'] = path;
      final uri = AcpJson.string(plan, 'uri');
      if (uri != null && uri.isNotEmpty) {
        fields['uri'] = uri;
        if (!fields.containsKey('path')) {
          final parsedUri = Uri.tryParse(uri);
          if (parsedUri != null &&
              parsedUri.scheme == 'file' &&
              parsedUri.path.isNotEmpty) {
            try {
              fields['path'] = Uri.decodeComponent(parsedUri.path);
            } on FormatException {
              // Not UTF-8, so there is no path to open; the link still shows.
            }
          }
        }
      }
      if (plan['type'] == 'items') fields['entries'] = plan['entries'];
      final markdown = AcpJson.string(plan, 'content');
      body = AcpMessageEntry(
        role: body.role,
        order: order,
        content: [
          if (markdown != null)
            AcpTextContent(markdown)
          else if (plan['type'] == 'file' && uri != null && uri.isNotEmpty)
            AcpTextContent('Plan file: $uri'),
        ],
      );
    } else {
      for (final key in const [
        'status',
        'state',
        'title',
        'description',
        'senderSessionId',
        'recipientSessionId',
        // The same message's row in the other session's transcript.
        'senderMessageId',
        'recipientMessageId',
      ]) {
        if (wire.containsKey(key)) fields[key] = wire[key];
      }
      if (kind == 'child') {
        final runtime = _childRuntimes[id];
        if (runtime != null) {
          if (runtime.agent != null) fields['agent'] = runtime.agent;
          if (runtime.providerId != null) {
            fields['providerId'] = runtime.providerId;
          }
          if (runtime.model != null) {
            fields['model'] = runtime.model;
          } else {
            fields.remove('model');
          }
          if (runtime.defaultModel != null) {
            fields['defaultModel'] = runtime.defaultModel;
          } else {
            fields.remove('defaultModel');
          }
        } else {
          fields
            ..remove('model')
            ..remove('defaultModel');
        }
      }
      if (kind == 'child' && wire.containsKey('prompt')) {
        final rawPrompt = wire['prompt'];
        if (rawPrompt is String) {
          fields['prompt'] = rawPrompt;
        } else if (rawPrompt == null) {
          fields.remove('prompt');
        }
      }
      final field = kind == 'compaction' ? 'summary' : 'content';
      if (update.kind.endsWith('_chunk')) {
        final block = AcpJson.objectField(wire, 'content');
        if (block != null) {
          body = body.appendContent(
            AcpContentBlock.fromJson(block),
            maxCoalescedTextChars: _maxCoalescedTextChars,
          );
        }
      } else if (wire.containsKey(field)) {
        revision = const DeepCollectionEquality().hash(wire[field]);
        body = AcpMessageEntry(
          role: body.role,
          order: order,
          isWhole: true,
          content: AcpJson.objectList(wire[field], AcpContentBlock.fromJson),
        );
      }
    }
    if (_encodeJsonBytes(fields) > _limits.maxEntryBytes) {
      if (fields.containsKey('prompt')) {
        final prompt = fields.remove('prompt');
        if (prompt is String) {
          final baseBytes = _encodeJsonBytes(fields);
          // `,"prompt":` adds 10 bytes inside the object, whereas
          // `_truncatedContentBlock` counts 23 bytes of `AcpTextContent`
          // framing around the same JSON-encoded string.
          final remaining = _limits.maxEntryBytes - baseBytes + 13;
          if (remaining > 0) {
            final truncated = _truncatedContentBlock(
              AcpTextContent(prompt),
              remaining,
            );
            if (truncated is AcpTextContent) {
              fields['prompt'] = truncated.text;
              if (_encodeJsonBytes(fields) > _limits.maxEntryBytes) {
                fields.remove('prompt');
              }
            }
          }
        }
        _overflowed = true;
      }
      if (_encodeJsonBytes(fields) > _limits.maxEntryBytes) {
        fields.clear();
        _overflowed = true;
      }
    }
    final record = AcpActivityRecord(
      order: order,
      kind: kind,
      id: id,
      scope: scope,
      fields: Map.unmodifiable(fields),
      body: _boundedMessageEntry(body),
      contentRevision: revision,
      updateSequence: ++_nextActivityUpdateSequence,
    );
    if (previous == null) {
      _entries.add(record);
      _totalBytes += approximateTimelineEntryBytes(record);
      _openMessages.remove(scope);
    } else {
      _replaceEntry(index, record);
    }
  }

  // Replay and live chunks can hit the text coalescing limit at different
  // offsets. Compare each run of text as a whole, preserving attachments.
  static Iterable<AcpContentBlock> _promptParts(
    List<AcpContentBlock> blocks,
  ) sync* {
    final text = StringBuffer();
    for (final block in blocks) {
      if (block is AcpTextContent) {
        text.write(block.text);
        continue;
      }
      if (text.isNotEmpty) {
        yield AcpTextContent(text.toString());
        text.clear();
      }
      yield block;
    }
    if (text.isNotEmpty) yield AcpTextContent(text.toString());
  }

  // Child output shares the timeline but does not separate root prompts.
  static bool _childOutput(AcpTimelineEntry entry) => switch (entry) {
    AcpMessageEntry() => entry.parentToolCallId != null,
    AcpToolCallEntry() => entry.parentToolCallId != null,
    AcpActivityRecord() => entry.scope != null || entry.kind == 'child',
    AcpQuestionResponseEntry() => entry.parentToolCallId != null,
    AcpModelChangeEntry() => false,
  };

  Iterable<int> _replayedInputsBefore(int index) sync* {
    for (var i = index - 1; i >= 0; i--) {
      final entry = _entries[i];
      if (_childOutput(entry)) continue;
      if (entry is! AcpMessageEntry ||
          entry.order < _turnStartOrder ||
          entry.role != AcpMessageRole.user ||
          entry.startedAt != null ||
          entry.droppedSize != 0 ||
          !(entry.messageId?.startsWith(_bridgeInputIdPrefix) ?? false)) {
        break;
      }
      yield i;
    }
  }

  // Joining a workspace chat between dispatch and the provider echo gives
  // us a provisional prompt in replay, then the provider's live message.
  // Only compare the consecutive provisional inputs at that boundary.
  int _reconcileReplayedPrompt(int index, AcpSessionUpdate update) {
    if (index < 1 ||
        (update.kind != 'user_message_chunk' &&
            update.kind != 'user_message') ||
        !_entries.skip(index + 1).every(_childOutput)) {
      return index;
    }
    final echo = _entries[index] as AcpMessageEntry;
    final id = echo.messageId;
    if (echo.startedAt == null ||
        echo.order <= _reconciledThroughOrder ||
        echo.parentToolCallId != null ||
        echo.isLocalPrompt ||
        id == null ||
        id.startsWith(_bridgeInputIdPrefix) ||
        echo.droppedSize != 0 ||
        acpMetaIsSubagentTurn(update.meta)) {
      return index;
    }

    final size = echo.streamedSize;
    if (size == 0) return index;
    // Avoid rebuilding long text runs on every partial chunk.
    final inputs = _replayedInputsBefore(index);
    if (!inputs.any(
      (i) => (_entries[i] as AcpMessageEntry).streamedSize == size,
    )) {
      return index;
    }
    final parts = _promptParts(echo.content).toList();
    var ambiguous = false;
    int? matched;
    for (final i in inputs) {
      final input = _entries[i] as AcpMessageEntry;
      if (input.streamedSize < size) continue;
      _PromptEcho? match = _PromptEcho(_promptParts(input.content).toList());
      for (final block in parts) {
        match = match!.advance(block, id);
        if (match == null) break;
      }
      if (match == null) continue;
      // A complete match for a short input can still be the beginning of
      // another input. Wait for the rest before replacing either row.
      if (match.complete) {
        matched ??= i;
      } else {
        ambiguous = true;
      }
    }
    if (matched == null) return index;
    if (ambiguous) {
      _ambiguousReplayEcho = (
        order: echo.order,
        target: _entries[matched].order,
      );
      return index;
    }
    return _adoptReplayEcho(matched, index);
  }

  // A new root message or tool, or the end of the turn, confirms the
  // shorter match. Wait until after looking up existing entries because
  // continuations can omit the parent metadata of the original update.
  bool _settleReplayEcho() {
    final pending = _ambiguousReplayEcho;
    if (pending == null) return false;
    _ambiguousReplayEcho = null;
    final index = _entries.lastIndexWhere(
      (entry) => entry.order == pending.order,
    );
    if (index < 1 || !_entries.skip(index + 1).every(_childOutput)) {
      return false;
    }
    final target = _replayedInputsBefore(index)
        .firstWhereOrNull((i) => _entries[i].order == pending.target);
    if (target == null) return false;
    _adoptReplayEcho(target, index);
    _openMessages.remove(null);
    return true;
  }

  // Preserve the row's position and use the provider ID for edits and cursors.
  int _adoptReplayEcho(int matched, int index) {
    final echo = _entries.removeAt(index) as AcpMessageEntry;
    _reconciledThroughOrder = echo.order;
    _totalBytes -= approximateTimelineEntryBytes(echo);
    _replaceEntry(
      matched,
      AcpMessageEntry(
        role: echo.role,
        order: _entries[matched].order,
        messageId: echo.messageId,
        startedAt: echo.startedAt,
        content: echo.content,
      ),
    );
    if (index < _entries.length) _rebuildIndexes();
    return matched;
  }

  void _rememberOpenTail(
    String? child,
    int messageIndex,
    AcpSessionUpdate update,
  ) {
    // The echo itself grew or was edited. Match its new contents afresh.
    if (_ambiguousReplayEcho?.order == _entries[messageIndex].order) {
      _ambiguousReplayEcho = null;
    }
    final index = child == null
        ? _reconcileReplayedPrompt(messageIndex, update)
        : messageIndex;
    final order = _entries[index].order;
    _openMessages[child] = (
      position: _dropped + index,
      order: order,
      plain: update.meta.isEmpty && update.extensions.isEmpty,
    );
    if (update is! AcpContentChunkUpdate) return;
    // Keep only one full pair of provider-owned metadata maps. Across
    // interleaved streams an uncertain metadata match starts a new block.
    _lastChunkOrder = order;
    _openTailMeta = update.meta;
    _openTailExtensions = update.extensions;
  }

  /// Cap on one coalesced text block. 4 KiB keeps block counts small while
  /// bounding per-chunk string concatenation work during high-frequency
  /// token streaming (8x less copying than 32 KiB).
  int get _maxCoalescedTextChars =>
      math.min(4 * 1024, _limits.maxEntryBytes ~/ 4);

  // A whole-message snapshot supersedes all pieces split by answers.
  // Keep the newest position and the answers themselves. An ID reused
  // across a local steer still represents separate root replies.
  int _removeEarlierResponseSegments(int index, AcpMessageEntry latest) {
    if (_lastResponseOrder < 0 || latest.role == AcpMessageRole.user) {
      return index;
    }
    var crossedAnswer = false;
    var retained = index;
    for (var i = index - 1; i >= 0; i--) {
      final entry = _entries[i];
      if (entry is AcpQuestionResponseEntry &&
          entry.parentToolCallId == latest.parentToolCallId) {
        crossedAnswer = true;
      }
      if (entry is! AcpMessageEntry) continue;
      if (latest.parentToolCallId == null && entry.isLocalPrompt) break;
      if (crossedAnswer &&
          entry.role == latest.role &&
          entry.messageId == latest.messageId &&
          entry.parentToolCallId == latest.parentToolCallId) {
        _totalBytes -= approximateTimelineEntryBytes(_entries.removeAt(i));
        retained--;
      }
    }
    if (retained != index) _rebuildIndexes();
    return retained;
  }

  void _applyMessageUpsert(
    AcpMessageUpdate update,
    String? child, {
    required bool live,
  }) {
    final role = _roleFor(update.kind);
    if (role == null || update.messageId.isEmpty) return;
    final parentToolCallId = child == null
        ? acpMetaParentToolCallId(update.meta)
        : acpChildGroup(child);
    final isSubagentTurn = child != null || acpMetaIsSubagentTurn(update.meta);
    if (!isSubagentTurn && role != AcpMessageRole.user) {
      _clearPendingUserEcho();
    }
    final correlatedBinding = (!isSubagentTurn && role == AcpMessageRole.user)
        ? _echoedRemoteUserMessages[update.messageId]
        : null;
    if (correlatedBinding == null &&
        !isSubagentTurn &&
        role == AcpMessageRole.user &&
        _displacedEchoes.containsKey(update.messageId)) {
      if (update.hasContent) {
        final displaced = _displacedEchoes[update.messageId]!;
        final original = displaced.binding.originalLocalContent;
        if (original != null) {
          displaced.binding.setEditedContent(
            _contentBlocksEqual(update.content, original)
                ? null
                : update.content,
          );
          _enforceEchoCacheBudget();
        }
      }
      return;
    }
    final correlatedMessageId = correlatedBinding?.localMessageId;
    if (correlatedMessageId == null &&
        !isSubagentTurn &&
        role == AcpMessageRole.user &&
        update.hasContent &&
        _consumePromptEchoUpsert(
          update.content,
          remoteMessageId: update.messageId,
        )) {
      return;
    }
    final messageId = correlatedMessageId ?? update.messageId;

    for (var i = _entries.length - 1; i >= 0; i--) {
      final entry = _entries[i];
      if (_wasRewound(entry)) continue;
      if (entry is AcpMessageEntry &&
          entry.role == role &&
          entry.messageId == messageId &&
          (entry.parentToolCallId == parentToolCallId ||
              (parentToolCallId == null &&
                  acpChildSessionId(entry.parentToolCallId) == null))) {
        if (!update.hasContent) return;
        final index = _removeEarlierResponseSegments(i, entry);
        _replaceEntry(
          index,
          AcpMessageEntry(
            role: entry.role,
            order: entry.order,
            messageId: entry.messageId,
            parentToolCallId: entry.parentToolCallId,
            queued: entry.queued,
            isWhole: true,
            startedAt: entry.startedAt,
            content: update.content,
          ),
        );
        if (correlatedBinding != null &&
            !correlatedBinding.authoritative &&
            correlatedBinding.originalLocalContent != null) {
          correlatedBinding.setEditedContent(
            _contentBlocksEqual(
                  update.content,
                  correlatedBinding.originalLocalContent!,
                )
                ? null
                : update.content,
          );
          _enforceEchoCacheBudget();
        }
        if (correlatedMessageId != null &&
            _promptEchoes[correlatedMessageId]?.remoteId == update.messageId) {
          _promptEchoes.remove(correlatedMessageId);
          if (correlatedMessageId == _pendingLocalUserMessageId) {
            _clearPendingUserEcho();
          }
        }
        // Editing a message from before an answer must not reopen it for
        // streaming across that answer.
        final answered =
            _lastResponseOrder > entry.order &&
            _entries
                .skip(index + 1)
                .any(
                  (later) =>
                      later is AcpQuestionResponseEntry &&
                      later.parentToolCallId == entry.parentToolCallId,
                );
        if (!answered) _rememberOpenTail(child, index, update);
        return;
      }
    }

    if (!isSubagentTurn) _settleReplayEcho();
    final entry = _boundedMessageEntry(
      AcpMessageEntry(
        role: role,
        order: _nextOrder++,
        messageId: messageId,
        parentToolCallId: parentToolCallId,
        isWhole: update.hasContent,
        startedAt: live ? _clock() : null,
        content: update.hasContent ? update.content : const <AcpContentBlock>[],
      ),
    );
    _totalBytes += approximateTimelineEntryBytes(entry);
    _entries.add(entry);
    _rememberOpenTail(child, _entries.length - 1, update);
  }

  bool _consumePromptEchoUpsert(
    List<AcpContentBlock> incoming, {
    required String remoteMessageId,
  }) {
    if (_promptEchoes.isEmpty) return false;
    const equality = DeepCollectionEquality();
    bool blocksMatch(_PromptEcho value) {
      if (value.blocks.length != incoming.length) return false;
      for (var i = 0; i < incoming.length; i++) {
        if (!equality.equals(value.blocks[i].toJson(), incoming[i].toJson())) {
          return false;
        }
      }
      return true;
    }

    if (remoteMessageId.startsWith(_localUserMessageIdPrefix)) {
      final correlated = _promptEchoes[remoteMessageId];
      if (correlated == null || !blocksMatch(correlated)) return false;
      _finishConsumedPromptEchoUpsert(
        remoteMessageId,
        remoteMessageId,
        remoteIdForAmbiguous: correlated.remoteId,
      );
      return true;
    }

    if (remoteMessageId.isNotEmpty) {
      for (final MapEntry(:key, :value) in _promptEchoes.entries) {
        if (value.remoteId != remoteMessageId) continue;
        if (!blocksMatch(value)) return false;
        _finishConsumedPromptEchoUpsert(key, remoteMessageId);
        return true;
      }

      for (final MapEntry(:key, :value) in _ambiguousEchoes.entries) {
        if (value.remoteId != remoteMessageId) continue;
        final pending = _promptEchoes[key];
        if (pending == null || !blocksMatch(pending)) continue;
        _finishConsumedPromptEchoUpsert(
          key,
          remoteMessageId,
          clearsAmbiguousStream: true,
        );
        return true;
      }
    }

    final eligible = <String>[];
    for (final MapEntry(:key, :value) in _promptEchoes.entries) {
      if (value.remoteId != null &&
          remoteMessageId.isNotEmpty &&
          value.remoteId != remoteMessageId) {
        continue;
      }
      if (!blocksMatch(value)) continue;
      eligible.add(key);
    }
    if (eligible.isEmpty) return false;

    String? chosen;
    if (_ambiguousEchoes.isNotEmpty &&
        remoteMessageId.isNotEmpty &&
        _ambiguousEchoes.values.any(
          (echo) => echo.remoteId != null && echo.remoteId != remoteMessageId,
        )) {
      for (final id in eligible) {
        if (!_ambiguousEchoes.containsKey(id)) {
          chosen = id;
          break;
        }
      }
      if (chosen == null) {
        final firstAmbiguous = _ambiguousEchoes.keys.first;
        for (final id in eligible) {
          if (id != firstAmbiguous) {
            chosen = id;
            break;
          }
        }
        if (chosen == null && _ambiguousEchoes.length > 1) {
          chosen = eligible.first;
        }
        if (chosen == null) return false;
      }
    }
    chosen ??= eligible.first;
    _finishConsumedPromptEchoUpsert(chosen, remoteMessageId);
    return true;
  }

  void _finishConsumedPromptEchoUpsert(
    String localMessageId,
    String remoteMessageId, {
    String? remoteIdForAmbiguous,
    bool clearsAmbiguousStream = false,
  }) {
    final removedEcho = _promptEchoes.remove(localMessageId);
    if (clearsAmbiguousStream) {
      _ambiguousEchoes.clear();
    } else if (_ambiguousEchoes.containsKey(localMessageId)) {
      final removed = _ambiguousEchoes.remove(localMessageId)!;
      final effectiveRemoteId =
          remoteIdForAmbiguous ??
          (remoteMessageId.isNotEmpty ? remoteMessageId : null);
      if (effectiveRemoteId != null && removed.remoteId == effectiveRemoteId) {
        _ambiguousEchoes.clear();
      } else if (_ambiguousEchoes.length == 1) {
        _commitEcho(_ambiguousEchoes.entries.single);
      }
    }
    if (localMessageId == _pendingLocalUserMessageId) {
      _clearPendingUserEcho();
    }
    _promoteQueuedPromptIfPresent(localMessageId);
    if (removedEcho != null) {
      _rememberEchoedRemoteUserMessage(
        remoteMessageId,
        localMessageId,
        originalLocalContent: removedEcho.blocks,
        authoritative:
            removedEcho.remoteIdAuthoritative ||
            _authoritativeRemoteIdsByLocal[localMessageId] == remoteMessageId,
      );
    }
  }

  void _applyToolCall(
    AcpToolCallUpdate update, {
    String? child,
    DateTime? timestamp,
  }) {
    final id = acpScopedToolId(child, update.toolCallId);
    if (update.toolCallId.isEmpty) return;
    if (child == null && !acpMetaIsSubagentTurn(update.meta)) {
      _clearPendingUserEcho();
    }
    final existingIndex = _toolCallIndex(id);
    if (existingIndex != null && existingIndex < _entries.length) {
      final existing = _entries[existingIndex];
      if (existing is AcpToolCallEntry) {
        final merged = _syncToolCallTerminals(
          existing.merge(update, child: child, timestamp: timestamp),
          child: child,
        );
        final absorbed = child == null
            ? _absorbMatchingSyntheticMcpUi(merged)
            : merged;
        final currentIndex = _toolCallIndex(id) ?? existingIndex;
        if (currentIndex < _entries.length) {
          _replaceEntry(currentIndex, absorbed);
        }
        return;
      }
    }
    final order = _nextOrder++;
    final merged = _syncToolCallTerminals(
      _newToolCall(id, order).merge(update, child: child, timestamp: timestamp),
      child: child,
    );
    final absorbed = child == null
        ? _absorbMatchingSyntheticMcpUi(merged)
        : merged;
    final entry = _boundedToolCall(absorbed);
    if (child == null &&
        entry.parentToolCallId == null &&
        !acpMetaIsSubagentTurn(update.meta)) {
      _settleReplayEcho();
    }
    _toolCallPositions[id] = _dropped + _entries.length;
    _totalBytes += approximateTimelineEntryBytes(entry);
    _entries.add(entry);
    // A tool call interrupts streaming in its own session.
    _openMessages.remove(child);
  }

  void _applyToolCallContentChunk(
    AcpToolCallContentChunkUpdate update, {
    String? child,
    DateTime? timestamp,
  }) {
    if (update.toolCallId.isEmpty) return;
    final id = acpScopedToolId(child, update.toolCallId);
    if (child == null && !acpMetaIsSubagentTurn(update.meta)) {
      _clearPendingUserEcho();
    }
    final existingIndex = _toolCallIndex(id);
    if (existingIndex != null && existingIndex < _entries.length) {
      final existing = _entries[existingIndex];
      if (existing is AcpToolCallEntry) {
        final updated = _syncToolCallTerminals(
          existing.appendToolContent(update.content, timestamp: timestamp),
          child: child,
        );
        _replaceEntry(existingIndex, updated);
        return;
      }
    }
    final order = _nextOrder++;
    final created = _syncToolCallTerminals(
      _newToolCall(
        id,
        order,
      ).appendToolContent(update.content, timestamp: timestamp),
      child: child,
    );
    final entry = _boundedToolCall(created);
    if (child == null &&
        entry.parentToolCallId == null &&
        !acpMetaIsSubagentTurn(update.meta)) {
      _settleReplayEcho();
    }
    _toolCallPositions[id] = _dropped + _entries.length;
    _totalBytes += approximateTimelineEntryBytes(entry);
    _entries.add(entry);
    _openMessages.remove(child);
  }

  String _scopedTerminalKey(String? child, String terminalId) => child == null
      ? terminalId
      : 'term\u0000${child.length}:$child$terminalId';

  _MutableDisplayTerminal _ensureTerminal(String? child, String terminalId) {
    final key = _scopedTerminalKey(child, terminalId);
    final existing = _terminals[key];
    if (existing != null) return existing;
    if (_terminals.length >= _kMaxRetainedTerminals) {
      _terminals.remove(_terminals.keys.first);
    }
    final created = _MutableDisplayTerminal(terminalId, order: _nextOrder);
    _terminals[key] = created;
    return created;
  }

  void _applyTerminalUpdate(AcpTerminalUpdate update, {String? child}) {
    if (update.terminalId.isEmpty) return;
    final state = _ensureTerminal(child, update.terminalId);
    if (update.hasCommand) state.command = update.command;
    if (update.hasCwd) state.cwd = update.cwd;
    if (update.hasSize) state.size = update.size;
    if (update.hasOutput) {
      state.decoder.replaceBase64Snapshot(update.outputBase64);
      state.hasWholeOutput = true;
    }
    if (update.hasExitStatus) {
      state.exitStatus = update.exitStatus;
      if (update.exitStatus != null) {
        state.decoder.flush();
      }
    }
    if (update.hasCapabilities) {
      state
        ..canCancel = update.canCancel
        ..hasCapabilities = true;
    }
    _syncTerminalToToolCalls(state.snapshot(), child: child);
  }

  void _applyTerminalOutputChunk(
    AcpTerminalOutputChunkUpdate update, {
    String? child,
  }) {
    if (update.terminalId.isEmpty) return;
    final state = _ensureTerminal(child, update.terminalId);
    state.decoder.addBase64Chunk(update.data);
    _syncTerminalToToolCalls(state.snapshot(), child: child);
  }

  AcpToolCallEntry _syncToolCallTerminals(
    AcpToolCallEntry entry, {
    String? child,
  }) {
    for (final item in entry.content) {
      if (item is AcpToolTerminal && item.terminalId.isNotEmpty) {
        final state = _terminals[_scopedTerminalKey(child, item.terminalId)];
        if (state != null) {
          return entry.withDisplayTerminal(state.snapshot());
        }
      }
    }
    return entry;
  }

  void _syncTerminalToToolCalls(AcpDisplayTerminal terminal, {String? child}) {
    final expectedParent = child == null ? null : acpChildGroup(child);
    for (var i = 0; i < _entries.length; i++) {
      final entry = _entries[i];
      if (entry is! AcpToolCallEntry) continue;
      if (child != null && entry.parentToolCallId != expectedParent) continue;
      if (child == null && acpChildSessionId(entry.parentToolCallId) != null) {
        continue;
      }
      final matches =
          entry.streamedTerminalId == terminal.terminalId ||
          entry.content.any(
            (item) =>
                item is AcpToolTerminal &&
                item.terminalId == terminal.terminalId,
          );
      if (matches) {
        _replaceEntry(i, entry.withDisplayTerminal(terminal));
      }
    }
  }

  /// If a synthetic `mcp-ui-<eventId>` entry arrived just before this real
  /// ACP tool call (same tool name and compatible arguments), absorbs its
  /// proxy-backed [McpUiAttachment]s into [entry] and removes the duplicate
  /// synthetic row.
  AcpToolCallEntry _absorbMatchingSyntheticMcpUi(AcpToolCallEntry entry) {
    if (entry.isSyntheticMcpUi) return entry;
    if (entry.mcpUiAttachments.any((a) => a.serverId != null)) return entry;
    final synthIndex = _findMatchingSyntheticIndex(entry);
    if (synthIndex == null) return entry;
    final synthetic = _entries[synthIndex] as AcpToolCallEntry;
    var mergedAttachments = entry.mcpUiAttachments;
    for (final attachment in synthetic.mcpUiAttachments) {
      mergedAttachments = _mergeProxyAttachmentIntoList(
        mergedAttachments,
        attachment,
      );
    }
    _totalBytes -= approximateTimelineEntryBytes(_entries.removeAt(synthIndex));
    _rebuildIndexes();
    return entry.withMcpUiAttachments(mergedAttachments);
  }

  int? _findMatchingToolCallIndex(McpUiToolEvent event) {
    final minIndex = math.max(0, _entries.length - 24);
    int? nameOnlyCandidate;
    for (var i = _entries.length - 1; i >= minIndex; i--) {
      final entry = _entries[i];
      if (entry is! AcpToolCallEntry || entry.isSyntheticMcpUi) continue;
      // Do not overwrite an entry already bound to a different MCP proxy event
      // for the same tool call.
      final hasDifferentEvent = entry.mcpUiAttachments.any(
        (attachment) =>
            attachment.serverId != null && attachment.id != event.eventId,
      );
      if (hasDifferentEvent) continue;
      if (!_toolCallMatchesName(entry, event.toolName)) continue;
      final entryInput = AcpJson.object(entry.rawInput);
      final eventArgs = event.arguments;
      if (entryInput != null &&
          entryInput.isNotEmpty &&
          eventArgs != null &&
          eventArgs.isNotEmpty) {
        if (const DeepCollectionEquality().equals(entryInput, eventArgs)) {
          return i;
        }
        // Conflicting non-empty arguments: keep searching for a better match.
        continue;
      }
      nameOnlyCandidate ??= i;
    }
    return nameOnlyCandidate;
  }

  int? _findMatchingSyntheticIndex(AcpToolCallEntry realEntry) {
    final minIndex = math.max(0, _entries.length - 24);
    int? nameOnlyCandidate;
    final realInput = AcpJson.object(realEntry.rawInput);
    for (var i = _entries.length - 1; i >= minIndex; i--) {
      final candidate = _entries[i];
      if (candidate is! AcpToolCallEntry || !candidate.isSyntheticMcpUi) {
        continue;
      }
      final synthToolName =
          candidate.mcpUiAttachments.firstOrNull?.toolName ?? candidate.name;
      if (synthToolName == null ||
          !_toolCallMatchesName(realEntry, synthToolName)) {
        continue;
      }
      final synthInput = AcpJson.object(candidate.rawInput);
      if (realInput != null &&
          realInput.isNotEmpty &&
          synthInput != null &&
          synthInput.isNotEmpty) {
        if (const DeepCollectionEquality().equals(realInput, synthInput)) {
          return i;
        }
        continue;
      }
      nameOnlyCandidate ??= i;
    }
    return nameOnlyCandidate;
  }

  void _replaceEntry(int index, AcpTimelineEntry updated) {
    _totalBytes -= approximateTimelineEntryBytes(_entries[index]);
    final bounded = switch (updated) {
      AcpToolCallEntry() => _boundedToolCall(updated),
      AcpActivityRecord() => updated,
      AcpModelChangeEntry() || AcpQuestionResponseEntry() => updated,
      AcpMessageEntry() => _boundedMessageEntry(updated),
    };
    _totalBytes += approximateTimelineEntryBytes(bounded);
    _entries[index] = bounded;
  }

  /// Bounds a single message entry's own accumulated size to
  /// [AcpTimelineLimits.maxEntryBytes], regardless of how many streamed
  /// chunks (potentially thousands, all sharing one message id) were merged
  /// into it.
  ///
  /// A per-chunk check alone is not enough: many small chunks that each stay
  /// under the cap can still accumulate without bound onto the same open
  /// message. This drops the oldest content blocks within the message first
  /// (preserving the most recent, most useful context, mirroring how the
  /// whole timeline drops its oldest entries), then truncates a single
  /// remaining oversized block as a last resort.
  AcpMessageEntry _boundedMessageEntry(AcpMessageEntry entry) {
    // Streamed text never carries media or inline MCP UI resources, so skip
    // the protected scans on that hot path.
    final hasProtectableBlock = entry.content.any(
      (b) => b is AcpMediaContent || b is AcpResourceContent,
    );
    final protectedBlocks = hasProtectableBlock
        ? <AcpContentBlock>{
            ..._protectedMedia<AcpImageContent>(
              entry.content,
              _limits.maxRetainedImageBytes,
            ),
            ..._protectedMedia<AcpAudioContent>(
              entry.content,
              _limits.maxRetainedAudioBytes,
            ),
            ..._protectedMcpUiResources(
              entry.content,
              _limits.maxRetainedMcpUiBytes,
            ),
          }
        : const <AcpContentBlock>{};
    int byteLimit(Iterable<AcpContentBlock> content) => math.min(
      _limits.maxTotalBytes,
      _limits.maxEntryBytes +
          (protectedBlocks.isEmpty
              ? 0
              : content.fold<int>(0, (sum, block) {
                  if (!protectedBlocks.contains(block)) return sum;
                  if (block is AcpMediaContent) {
                    return sum + block.dataLength;
                  }
                  return sum + approximateContentBlockBytes(block);
                })),
    );
    if (_approximateMessageBytes(entry) <= byteLimit(entry.content)) {
      return entry;
    }
    _overflowed = true;
    final content = List<AcpContentBlock>.of(entry.content);
    var total = _approximateMessageBytes(entry);
    while (content.isNotEmpty && total > byteLimit(content)) {
      final unprotected = <int>[
        for (var index = 0; index < content.length; index++)
          if (!protectedBlocks.contains(content[index])) index,
      ];
      if (content.length > 1 && unprotected.length != 1) {
        // Shrink oversized unprotected non-text blocks (such as embedded
        // resource blobs or over-budget media) before dropping earlier text
        // blocks so a large attachment never wipes out the prompt text.
        final shrink = _largestShrinkableNonTextBlock(
          content,
          unprotected,
          total: total,
          limit: byteLimit(content),
        );
        if (shrink != null) {
          final previousBytes = approximateContentBlockBytes(
            content[shrink.index],
          );
          content[shrink.index] = shrink.replacement;
          total = total - previousBytes + shrink.replacementBytes;
          continue;
        }
        final index = unprotected.isEmpty ? 0 : unprotected.first;
        total -= approximateContentBlockBytes(content.removeAt(index));
        continue;
      }
      final index = unprotected.isEmpty ? 0 : unprotected.single;
      final block = content[index];
      final otherBytes = total - approximateContentBlockBytes(block);
      final replacement = _truncatedContentBlock(
        block,
        math.max(0, byteLimit(content) - otherBytes),
      );
      content[index] = replacement;
      total = otherBytes + approximateContentBlockBytes(replacement);
      // Keep a bounded explanation even when a synthetic limit cannot fit
      // the marker itself. Otherwise continue if image metadata still exceeds
      // the ordinary budget after the unprotected content was trimmed.
      if (content.length == 1 || total <= byteLimit(content)) break;
      if (approximateContentBlockBytes(replacement) >=
          approximateContentBlockBytes(block)) {
        total -= approximateContentBlockBytes(content.removeAt(index));
      }
    }
    return AcpMessageEntry(
      role: entry.role,
      order: entry.order,
      messageId: entry.messageId,
      parentToolCallId: entry.parentToolCallId,
      queued: entry.queued,
      isWhole: entry.isWhole,
      droppedSize:
          entry.droppedSize +
          math.max(0, acpContentSize(entry.content) - acpContentSize(content)),
      startedAt: entry.startedAt,
      content: content,
    );
  }

  /// Newest-first media blocks of type [T] whose decoded size fits within
  /// [decodedByteBudget]; these are kept intact while the entry is bounded.
  Set<T> _protectedMedia<T extends AcpMediaContent>(
    List<AcpContentBlock> content,
    int decodedByteBudget,
  ) {
    var remaining = decodedByteBudget;
    final protected = <T>{};
    for (final block in content.reversed) {
      if (block is! T || block.dataLength == 0) continue;
      final decodedBytes = switch (block) {
        AcpImageContent(:final latePicture?) => latePicture.decodedSize,
        _ => _approximateBase64DecodedBytes(block.data),
      };
      if (decodedBytes <= 0 || decodedBytes > remaining) continue;
      protected.add(block);
      remaining -= decodedBytes;
    }
    return protected;
  }

  int _approximateBase64DecodedBytes(String encoded) {
    var padding = 0;
    if (encoded.endsWith('==')) {
      padding = 2;
    } else if (encoded.endsWith('=')) {
      padding = 1;
    }
    return ((encoded.length * 3) ~/ 4) - padding;
  }

  /// Newest-first inline MCP UI resource blocks whose approximate byte size
  /// fits within [byteBudget]; kept intact while a message entry is bounded.
  Set<AcpResourceContent> _protectedMcpUiResources(
    List<AcpContentBlock> content,
    int byteBudget,
  ) {
    var remaining = byteBudget;
    final protected = <AcpResourceContent>{};
    for (final block in content.reversed) {
      if (block is! AcpResourceContent) continue;
      if (!isMcpUiEmbeddedResource(block.resource)) continue;
      final bytes = approximateContentBlockBytes(block);
      if (bytes <= 0 || bytes > remaining) continue;
      protected.add(block);
      remaining -= bytes;
    }
    return protected;
  }

  /// Truncates a merged tool-call entry so its retained payload stays under
  /// [AcpTimelineLimits.maxEntryBytes], while protecting MCP UI attachments up
  /// to [AcpTimelineLimits.maxRetainedMcpUiBytes].
  AcpToolCallEntry _boundedToolCall(AcpToolCallEntry entry) {
    final protectedAttachments = <McpUiAttachment>[];
    var protectedAttachmentBytes = 0;
    var uiBudgetRemaining = _limits.maxRetainedMcpUiBytes;
    for (final attachment in entry.mcpUiAttachments) {
      final bytes = attachment.approximateBytes;
      if (bytes <= uiBudgetRemaining) {
        protectedAttachments.add(attachment);
        protectedAttachmentBytes += bytes;
        uiBudgetRemaining -= bytes;
      }
    }
    var protectedInlineContentBytes = 0;
    for (final item in entry.content) {
      if (_isMcpUiToolContent(item)) {
        final bytes = _approximateToolContentBytes(item);
        if (bytes <= uiBudgetRemaining) {
          protectedInlineContentBytes += bytes;
          uiBudgetRemaining -= bytes;
        }
      }
    }
    final budget = math.min(
      _limits.maxTotalBytes,
      _limits.maxEntryBytes +
          protectedAttachmentBytes +
          protectedInlineContentBytes,
    );
    if (_approximateToolCallBytes(entry) <= budget) {
      return entry;
    }
    _overflowed = true;
    final boundedMeta = _boundedToolMeta(
      entry.meta,
      maxBytes: math.min(4096, budget ~/ 4),
    );
    final keptAttachments = <McpUiAttachment>[];
    var attachmentBudget = math.min(
      _limits.maxTotalBytes,
      _limits.maxRetainedMcpUiBytes,
    );
    for (final attachment in entry.mcpUiAttachments) {
      final bytes = attachment.approximateBytes;
      if (bytes <= attachmentBudget) {
        keptAttachments.add(attachment);
        attachmentBudget -= bytes;
      }
    }
    final keptAttachmentsBytes = keptAttachments.fold<int>(
      0,
      (sum, a) => sum + a.approximateBytes,
    );
    final fixedBytes =
        entry.toolCallId.length +
        (entry.parentToolCallId?.length ?? 0) +
        (boundedMeta.isEmpty ? 0 : _approximateJsonBytes(boundedMeta)) +
        keptAttachmentsBytes +
        // Reserve baseline null-field cost (4 bytes each for rawInput/rawOutput).
        8;
    var remaining = math.max(0, budget - fixedBytes);
    String? admitMetadataString(String? value, {required int maxBytes}) {
      if (value == null) return null;
      final bytes = _utf8ByteLength(value);
      if (bytes > remaining || bytes > maxBytes) return null;
      remaining -= bytes;
      return value;
    }

    final streamedId = admitMetadataString(
      entry.streamedTerminalId,
      maxBytes: 256,
    );
    final streamedCwd = admitMetadataString(
      entry.streamedTerminalCwd,
      maxBytes: 4096,
    );
    final streamedSignal = admitMetadataString(
      entry.streamedTerminalSignal,
      maxBytes: 128,
    );
    var title = entry.title;
    if (title != null) {
      final titleBudget = math.min(remaining, 256);
      if (utf8.encode(title).length > titleBudget) {
        title = String.fromCharCodes(title.runes.take(titleBudget ~/ 4));
      }
      remaining -= utf8.encode(title).length;
    }
    var name = entry.name;
    if (name != null) {
      final nameBudget = math.min(remaining, 128);
      if (utf8.encode(name).length > nameBudget) {
        name = String.fromCharCodes(name.runes.take(nameBudget ~/ 4));
      }
      remaining -= utf8.encode(name).length;
    }
    var reason = entry.reason;
    if (reason != null) {
      final reasonBudget = math.min(remaining, 512);
      if (_utf8ByteLength(reason) > reasonBudget) {
        reason = _truncateUtf8String(reason, reasonBudget, keepTail: false);
      }
      remaining -= _utf8ByteLength(reason);
    }
    // Terminal references and diffs are what the row renders once oversized raw
    // payloads are trimmed, so admit them before bulkier content blocks. Kept
    // items stay in their original order.
    final byCost = List<int>.generate(entry.content.length, (i) => i)
      ..sort((a, b) {
        final rank =
            _toolContentRank(entry.content[a]) -
            _toolContentRank(entry.content[b]);
        return rank != 0 ? rank : a - b;
      });
    final keptContent = <int, AcpToolContent>{};
    // The extra inline UI allowance must never pay for comparing file
    // versions. Charge each upgrade from a marker only its additional cost.
    var diffBudget = _limits.maxEntryBytes;
    void admitContent(int index, AcpToolContent item) {
      final kept = keptContent[index];
      final bytes =
          _approximateToolContentBytes(item) -
          (kept == null ? 0 : _approximateToolContentBytes(kept));
      if (bytes > remaining) return;
      if (item is AcpToolDiff) {
        if (bytes > diffBudget) return;
        diffBudget -= bytes;
      }
      keptContent[index] = item;
      remaining -= bytes;
    }

    // Reserve a notice per diff before expanding file lists or comparing
    // text. If even these notices overflow, remember that for the card.
    final diffs = entry.content.indexed.where((item) => item.$2 is AcpToolDiff);
    for (final (index, item as AcpToolDiff) in diffs) {
      final AcpToolDiff(:path, :changes) = item;
      admitContent(
        index,
        changes.length > 1
            ? AcpToolDiff.leftOut('${changes.length} files changed')
            : AcpToolDiff.leftOut(path, changes: changes),
      );
    }
    for (final (index, item as AcpToolDiff) in diffs) {
      final AcpToolDiff(:path, :changes) = item;
      if (changes.length > 1) {
        admitContent(index, AcpToolDiff.leftOut(path, changes: changes));
      }
    }
    for (final index in byCost) {
      admitContent(index, entry.content[index]);
    }
    final locations = <AcpToolLocation>[];
    for (final location in entry.locations) {
      final bytes = _approximateToolLocationBytes(location);
      if (bytes > remaining) continue;
      locations.add(location);
      remaining -= bytes;
    }

    // Distribute the remaining entry budget across streamed terminal output,
    // rawInput (head-preserving structured truncation), and rawOutput
    // (tail-preserving structured truncation) so structured keys stay intact.
    final payloadParts =
        (entry.streamedTerminalOutput != null ? 1 : 0) +
        (entry.rawInput != null ? 1 : 0) +
        (entry.rawOutput != null ? 1 : 0);
    var remainingParts = payloadParts;

    var streamedOutput = entry.streamedTerminalOutput;
    var streamedTruncated = entry.streamedTerminalOutputTruncated;
    if (streamedOutput != null) {
      final share = remainingParts > 0 ? remaining ~/ remainingParts : 0;
      remainingParts--;
      if (_utf8ByteLength(streamedOutput) > share) {
        streamedOutput = _truncateUtf8String(
          streamedOutput,
          share,
          keepTail: true,
        );
        streamedTruncated = true;
      }
      remaining = math.max(0, remaining - _utf8ByteLength(streamedOutput));
    }

    var rawInput = entry.rawInput;
    if (rawInput != null) {
      final share = (remainingParts > 0 ? remaining ~/ remainingParts : 0) + 4;
      remainingParts--;
      rawInput = _boundStructuredToolPayload(rawInput, share, keepTail: false);
      final used = math.max(0, _approximateJsonBytes(rawInput) - 4);
      remaining = math.max(0, remaining - used);
    }

    final boundedImageState =
        !entry._imageState.restricted &&
            _rawOutputHasRestrictedMedia(entry.rawOutput)
        ? (embedded: 0, links: 0, restricted: true)
        : entry._imageState;

    var rawOutput = entry.rawOutput;
    if (rawOutput != null) {
      final share = remaining + 4;
      rawOutput = _boundStructuredToolPayload(rawOutput, share, keepTail: true);
    }

    return AcpToolCallEntry._(
      toolCallId: entry.toolCallId,
      order: entry.order,
      title: title,
      name: name,
      reason: reason,
      toolKind: entry.toolKind,
      status: entry.status,
      imageState: boundedImageState,
      content: [for (var i = 0; i < entry.content.length; i++) ?keptContent[i]],
      hasWholeContent: entry.hasWholeContent,
      contentTruncated:
          entry.contentTruncated || keptContent.length < entry.content.length,
      hasUnlistedDiffs:
          entry.hasUnlistedDiffs ||
          diffs.any((diff) => !keptContent.containsKey(diff.$1)),
      locations: locations,
      rawInput: rawInput,
      rawOutput: rawOutput,
      canCancel: entry.canCancel,
      hasCapabilities: entry.hasCapabilities,
      parentToolCallId: entry.parentToolCallId,
      isSubagent: entry.isSubagent,
      meta: boundedMeta,
      mcpUiAttachments: keptAttachments,
      startedAt: entry.startedAt,
      updatedAt: entry.updatedAt,
      completedAt: entry.completedAt,
      streamUpdateCount: entry.streamUpdateCount,
      streamedTerminalOutput: streamedOutput,
      streamedTerminalOutputTruncated: streamedTruncated,
      streamedTerminalId: streamedId,
      streamedTerminalCwd: streamedCwd,
      streamedTerminalExitCode: entry.streamedTerminalExitCode,
      streamedTerminalSignal: streamedSignal,
    );
  }

  static int _toolContentRank(AcpToolContent content) => switch (content) {
    AcpToolTerminal() || AcpToolSessionReference() => 0,
    AcpToolDiff() => 1,
    AcpToolContentBlock() => 2,
    AcpUnknownToolContent() => 3,
  };

  /// Drops the oldest entries so the timeline stays within its entry-count
  /// and total-byte budgets, preserving the most recent context.
  ///
  /// At the limit every new entry drops one, so this takes out only what
  /// points at the dropped entries rather than call [_rebuildIndexes].
  void _enforceLimits() {
    final droppedBefore = _dropped;
    while (_entries.length > _limits.maxEntries ||
        (_totalBytes > _limits.maxTotalBytes && _entries.length > 1)) {
      final dropped = _entries.removeAt(0);
      final position = _dropped++;
      _totalBytes -= approximateTimelineEntryBytes(dropped);
      _overflowed = true;
      if (dropped is AcpMessageEntry) {
        if (dropped.messageId case final id?) {
          _forgetSteerEcho(id, enforceLimits: false);
          _forgetEchoedRemoteUserMessageIds(id);
        }
      } else if (dropped is AcpToolCallEntry) {
        // Unless a newer entry has the ID.
        if (_toolCallPositions[dropped.toolCallId] == position) {
          _toolCallPositions.remove(dropped.toolCallId);
        }
      } else if (dropped is AcpActivityRecord && dropped.kind == 'child') {
        _markChildEvicted(dropped.id);
      }
    }
    if (_dropped != droppedBefore) {
      _openMessages.removeWhere((_, open) => open.position < _dropped);
      _forgetPendingPromptIfGone();
    }
  }

  void _rememberChildLabel(String id, Map<String, Object?> wire) {
    final previous = _childLabels.remove(id);
    final title = wire.containsKey('title')
        ? _normalizeChildLabel(wire['title'])
        : previous?.title;
    final description = wire.containsKey('description')
        ? _normalizeChildLabel(wire['description'])
        : previous?.description;
    if (_childLabels.length >= _kMaxRetainedChildLabels) {
      _childLabels.remove(_childLabels.keys.first);
    }
    _childLabels[id] = (title: title, description: description);
  }

  void _rememberChildRuntime(
    String id,
    Map<String, Object?> wire, {
    String? scope,
  }) {
    final meta = AcpJson.object(wire['_meta']);
    final mssh = AcpJson.object(meta?['monkeyssh']);

    String? firstString(Map<String, Object?>? map, List<String> keys) {
      if (map == null) return null;
      for (final key in keys) {
        final normalized = _normalizeChildLabel(map[key]);
        if (normalized != null) return normalized;
      }
      return null;
    }

    String? providerMetaModel() {
      if (meta == null) return null;
      for (final MapEntry(:value) in acpProviderToolMetaNamespaces(meta)) {
        final found = firstString(value, const [
          'modelName',
          'model',
          'modelId',
          'model_name',
          'model_id',
        ]);
        if (found != null) return found;
      }
      return null;
    }

    final incomingAgent =
        firstString(mssh, const ['agent', 'agentLabel', 'providerLabel']) ??
        firstString(wire, const ['agent', 'agentLabel', 'providerLabel']);
    final incomingProviderId =
        firstString(mssh, const ['providerId', 'agentId']) ??
        firstString(wire, const ['providerId', 'agentId']);
    final incomingModel =
        firstString(mssh, const ['model', 'modelName', 'modelId']) ??
        firstString(wire, const ['modelName', 'model', 'modelId']) ??
        providerMetaModel();
    final incomingDefaultModel = firstString(mssh, const ['defaultModel']);
    final trimmedScope = scope?.trim();
    final incomingParent =
        trimmedScope != null && trimmedScope.isNotEmpty && trimmedScope != id
        ? trimmedScope
        : null;
    final clearsModel =
        incomingModel == null &&
        ((wire.containsKey('model') && wire['model'] == null) ||
            (mssh != null &&
                mssh.containsKey('model') &&
                mssh['model'] == null));

    if (incomingAgent == null &&
        incomingProviderId == null &&
        incomingModel == null &&
        incomingDefaultModel == null &&
        incomingParent == null &&
        !clearsModel) {
      return;
    }

    final previous = _childRuntimes.remove(id);
    final merged = AcpChildRuntime(
      agent: incomingAgent ?? previous?.agent,
      providerId: incomingProviderId ?? previous?.providerId,
      model: clearsModel ? null : (incomingModel ?? previous?.model),
      defaultModel: (clearsModel || incomingModel != null)
          ? null
          : (incomingDefaultModel ?? previous?.defaultModel),
      parentSessionId: incomingParent ?? previous?.parentSessionId,
    );
    if (merged.isEmpty) return;
    if (_childRuntimes.length >= _kMaxRetainedChildLabels) {
      _childRuntimes.remove(_childRuntimes.keys.first);
    }
    _childRuntimes[id] = merged;
  }

  void _markChildEvicted(String id) {
    _evictedChildren.remove(id);
    if (_evictedChildren.length >= _kMaxRetainedChildLabels) {
      _evictedChildren.remove(_evictedChildren.first);
    }
    _evictedChildren.add(id);
  }

  /// The index of the newest entry of tool call [id].
  int? _toolCallIndex(String? id) => switch (_toolCallPositions[id]) {
    final position? => position - _dropped,
    null => null,
  };

  /// How often all positions were found again, for tests.
  @visibleForTesting
  int debugIndexRebuilds = 0;

  /// Finds all positions again, which must change nothing that shows.
  @visibleForTesting
  void debugRebuildIndexes() => _rebuildIndexes();

  /// Finds every position again after entries were moved or were removed
  /// from between others.
  void _rebuildIndexes() {
    debugIndexRebuilds++;
    final openByOrder = {
      for (final entry in _openMessages.entries) entry.value.order: entry,
    };
    _dropped = 0;
    _openMessages.clear();
    _toolCallPositions.clear();
    for (var i = 0; i < _entries.length; i++) {
      final entry = _entries[i];
      final open = openByOrder[entry.order];
      if (open != null) {
        _openMessages[open.key] = (
          position: i,
          order: entry.order,
          plain: open.value.plain,
        );
      }
      if (entry is AcpToolCallEntry) {
        _toolCallPositions[entry.toolCallId] = i;
      }
    }
    _forgetPendingPromptIfGone();
  }

  void _forgetPendingPromptIfGone() {
    final pendingId = _pendingLocalUserMessageId;
    if (pendingId != null &&
        !_entries.reversed.whereType<AcpMessageEntry>().any(
          (entry) => entry.messageId == pendingId,
        )) {
      _clearPendingUserEcho();
    }
  }

  bool _consumePromptEcho(AcpContentBlock chunk, String? remoteId) {
    if (_promptEchoes.isEmpty) return false;
    if (_ambiguousEchoes.isNotEmpty) {
      final continued = _matchingEchoes(_ambiguousEchoes, chunk, remoteId);
      if (continued.isNotEmpty) {
        _recordEchoMatches(continued);
        return true;
      }
      // This chunk starts another message. Prefer the previous candidate
      // that had reached the end of its prompt or content block.
      final previous = _ambiguousEchoes.entries;
      _commitEcho(
        previous.firstWhere(
          (entry) => entry.value.complete,
          orElse: () => previous.firstWhere(
            (entry) => entry.value.textOffset == 0,
            orElse: () => previous.first,
          ),
        ),
      );
    }
    final fresh = _matchingEchoes(_promptEchoes, chunk, remoteId);
    if (fresh.isEmpty) return false;
    _recordEchoMatches(fresh);
    return true;
  }

  Map<String, _PromptEcho> _matchingEchoes(
    Map<String, _PromptEcho> candidates,
    AcpContentBlock chunk,
    String? remoteId,
  ) {
    if (remoteId != null && remoteId.isNotEmpty) {
      if (remoteId.startsWith(_localUserMessageIdPrefix)) {
        final correlated = candidates[remoteId];
        if (correlated == null) return const {};
        final advanced = correlated.advance(
          chunk,
          correlated.remoteId == null ? remoteId : null,
        );
        return advanced == null ? const {} : {remoteId: advanced};
      }
      final boundLocalId = _echoedRemoteUserMessages[remoteId]?.localMessageId;
      if (boundLocalId != null) {
        final bound = candidates[boundLocalId];
        if (bound == null) return const {};
        final advanced = bound.advance(chunk, remoteId);
        return advanced == null ? const {} : {boundLocalId: advanced};
      }
      var hasOwner = false;
      final owned = <String, _PromptEcho>{};
      for (final MapEntry(:key, :value) in candidates.entries) {
        if (value.remoteId != remoteId) continue;
        hasOwner = true;
        final advanced = value.advance(chunk, remoteId);
        if (advanced != null) {
          owned[key] = advanced;
        }
      }
      if (hasOwner) return owned;
    }
    return {
      for (final MapEntry(:key, :value) in candidates.entries)
        key: ?value.advance(chunk, remoteId),
    };
  }

  void _recordEchoMatches(Map<String, _PromptEcho> matches) {
    if (matches.length == 1 || matches.values.every((echo) => echo.complete)) {
      _commitEcho(matches.entries.first);
    } else {
      _ambiguousEchoes
        ..clear()
        ..addAll(matches);
    }
  }

  void _commitEcho(MapEntry<String, _PromptEcho> match) {
    _ambiguousEchoes.clear();
    if (match.value.complete) {
      _promptEchoes.remove(match.key);
    } else {
      _promptEchoes[match.key] = match.value;
    }
    _promoteQueuedPromptIfPresent(match.key);
    if (match.value.remoteId case final remoteId? when remoteId.isNotEmpty) {
      final existing = _echoedRemoteUserMessages[remoteId];
      _rememberEchoedRemoteUserMessage(
        remoteId,
        match.key,
        originalLocalContent: match.value.blocks,
        authoritative:
            (existing?.localMessageId == match.key &&
                existing!.authoritative) ||
            match.value.remoteIdAuthoritative ||
            _authoritativeRemoteIdsByLocal[match.key] == remoteId,
        editedContent: existing?.localMessageId == match.key
            ? existing!.editedContent
            : null,
      );
    }
    if (match.key == _pendingLocalUserMessageId) {
      _shouldSuppressUserEcho(match.value.remoteId);
    }
  }

  bool _shouldSuppressUserEcho(String? remoteMessageId) {
    if (_pendingLocalUserMessageId == null) {
      return false;
    }
    if (!_suppressingUserEcho) {
      _suppressingUserEcho = true;
      _suppressedUserEchoMessageId = remoteMessageId;
      return true;
    }
    if (_suppressedUserEchoMessageId == remoteMessageId) {
      return true;
    }
    _clearPendingUserEcho();
    return false;
  }

  void _clearPendingUserEcho() {
    final pending = _promptEchoes[_pendingLocalUserMessageId];
    if (!_ambiguousEchoes.containsKey(_pendingLocalUserMessageId) &&
        (pending == null || (pending.index == 0 && pending.textOffset == 0))) {
      _promptEchoes.remove(_pendingLocalUserMessageId);
    }
    _pendingLocalUserMessageId = null;
    _suppressingUserEcho = false;
    _suppressedUserEchoMessageId = null;
  }

  static AcpMessageRole? _roleFor(String kind) => switch (kind) {
    'user_message_chunk' || 'user_message' => AcpMessageRole.user,
    'agent_message_chunk' || 'agent_message' => AcpMessageRole.agent,
    'agent_thought_chunk' || 'agent_thought' => AcpMessageRole.thought,
    _ => null,
  };
}

final class _MutableDisplayTerminal {
  _MutableDisplayTerminal(this.terminalId, {this.order = 0});

  /// Goes on from [terminal].
  factory _MutableDisplayTerminal.of(AcpDisplayTerminal terminal) =>
      _MutableDisplayTerminal(terminal.terminalId)
        ..command = terminal.command
        ..cwd = terminal.cwd
        ..size = terminal.size
        ..exitStatus = terminal.exitStatus
        ..hasWholeOutput = terminal.hasWholeOutput
        ..canCancel = terminal.canCancel
        ..hasCapabilities = terminal.hasCapabilities
        ..decoder.restore(
          terminal.output,
          truncated: terminal.outputTruncated,
          strayBytes: terminal.strayBytes,
          pendingBytes: terminal.pendingBytes,
        );

  final String terminalId;

  /// The order that the next entry had when this came.
  final int order;
  final AcpV2TerminalDecoder decoder = AcpV2TerminalDecoder();
  String? command;
  String? cwd;
  AcpTerminalSize? size;
  AcpDisplayTerminalExitStatus? exitStatus;
  bool hasWholeOutput = false;
  bool canCancel = false;
  bool hasCapabilities = false;

  AcpDisplayTerminal snapshot() => AcpDisplayTerminal(
    terminalId: terminalId,
    command: command,
    cwd: cwd,
    size: size,
    output: decoder.output,
    strayBytes: decoder.strayBytes,
    pendingBytes: decoder.pendingBytes,
    hasWholeOutput: hasWholeOutput,
    outputTruncated: decoder.truncated,
    exitStatus: exitStatus,
    canCancel: canCancel,
    hasCapabilities: hasCapabilities,
  );
}

bool _isMcpUiToolContent(AcpToolContent item) =>
    item is AcpToolContentBlock &&
    item.content is AcpResourceContent &&
    isMcpUiEmbeddedResource((item.content as AcpResourceContent).resource);

AcpJsonMap _boundedToolMeta(AcpJsonMap meta, {int maxBytes = 4096}) {
  if (meta.isEmpty || maxBytes <= 2) return const <String, Object?>{};
  if (_approximateJsonBytes(meta) <= maxBytes) return meta;
  final preserved = <String, Object?>{};
  bool tryPreserve(String key, Object value) {
    final candidate = <String, Object?>{...preserved, key: value};
    if (_approximateJsonBytes(candidate) <= maxBytes) {
      preserved[key] = value;
      return true;
    }
    return false;
  }

  for (final key in const <String>[
    'terminal_info',
    'terminal_exit',
    'toolName',
    'tool_name',
    'parentToolCallId',
    'parentToolUseId',
    'parent_tool_call_id',
    'parent_tool_use_id',
    'subagent',
    'reason',
    'explanation',
    'justification',
    'description',
    'summary',
  ]) {
    final value = meta[key];
    if (value == null) continue;
    tryPreserve(key, value);
  }
  for (final MapEntry(:key, :value) in acpProviderToolMetaNamespaces(meta)) {
    if (!tryPreserve(key, value)) {
      final compacted = compactAcpProviderMetaNamespace(value);
      if (compacted.isNotEmpty) {
        tryPreserve(key, compacted);
      }
    }
  }
  final toolMeta = McpUiToolMeta.tryFromMeta(meta);
  if (toolMeta != null) {
    tryPreserve('ui', toolMeta.toJson());
  }
  return preserved.isEmpty
      ? const <String, Object?>{}
      : AcpJson.immutableObject(preserved);
}

bool _isTerminalToolStatus(AcpToolStatus? status) =>
    status == AcpToolStatus.completed ||
    status == AcpToolStatus.failed ||
    status == AcpToolStatus.cancelled;

({
  String? terminalId,
  String? cwd,
  String? outputChunk,
  int? exitCode,
  String? signal,
})
_extractTerminalMetaDelta(AcpJsonMap meta) {
  if (meta.isEmpty) {
    return (
      terminalId: null,
      cwd: null,
      outputChunk: null,
      exitCode: null,
      signal: null,
    );
  }
  String? terminalId;
  String? cwd;
  String? outputChunk;
  int? exitCode;
  String? signal;

  final info = AcpJson.objectField(meta, 'terminal_info');
  if (info != null) {
    terminalId ??=
        AcpJson.identifier(info, 'terminal_id') ??
        AcpJson.identifier(info, 'terminalId');
    final infoCwd = AcpJson.string(info, 'cwd');
    if (infoCwd != null && infoCwd.isNotEmpty) cwd = infoCwd;
  }

  final output =
      AcpJson.objectField(meta, 'terminal_output') ??
      AcpJson.objectField(meta, 'terminal_output_delta');
  if (output != null) {
    terminalId ??=
        AcpJson.identifier(output, 'terminal_id') ??
        AcpJson.identifier(output, 'terminalId');
    final data = AcpJson.string(output, 'data');
    if (data != null && data.isNotEmpty) outputChunk = data;
  }

  final exit = AcpJson.objectField(meta, 'terminal_exit');
  if (exit != null) {
    terminalId ??=
        AcpJson.identifier(exit, 'terminal_id') ??
        AcpJson.identifier(exit, 'terminalId');
    exitCode =
        AcpJson.integer(exit, 'exit_code') ?? AcpJson.integer(exit, 'exitCode');
    final exitSignal = AcpJson.string(exit, 'signal');
    if (exitSignal != null && exitSignal.isNotEmpty) signal = exitSignal;
  }

  return (
    terminalId: terminalId,
    cwd: cwd,
    outputChunk: outputChunk,
    exitCode: exitCode,
    signal: signal,
  );
}

AcpJsonMap _mergeToolMeta(AcpJsonMap existing, AcpJsonMap incoming) {
  if (incoming.isEmpty) return existing;
  final merged = <String, Object?>{...existing};
  for (final entry in incoming.entries) {
    // Incremental terminal_output chunks are accumulated in
    // AcpToolCallEntry.streamedTerminalOutput; omit the raw chunk here so
    // meta stays small and never overwrites/duplicates streaming data.
    if (entry.key == 'terminal_output' ||
        entry.key == 'terminal_output_delta') {
      continue;
    }
    merged[entry.key] = entry.value;
  }
  return merged;
}

/// Returns the last [maxCodeUnits] UTF-16 code units of [value] without
/// splitting a surrogate pair at the leading boundary.
String _tailSubstring(String value, int maxCodeUnits) {
  if (value.length <= maxCodeUnits) return value;
  var start = value.length - maxCodeUnits;
  if (start > 0 &&
      start < value.length &&
      (value.codeUnitAt(start) & 0xFC00) == 0xDC00) {
    start++;
  }
  return value.substring(start);
}

/// Returns a prefix or suffix of [value] whose UTF-8 length fits [maxBytes],
/// never splitting UTF-16 surrogate pairs.
String _truncateUtf8String(
  String value,
  int maxBytes, {
  required bool keepTail,
}) {
  if (maxBytes <= 0 || value.isEmpty) return '';
  if (value.length <= maxBytes && _utf8ByteLength(value) <= maxBytes) {
    return value;
  }
  const marker = '…';
  final markerBytes = _utf8ByteLength(marker);
  if (maxBytes <= markerBytes) return '';
  final bodyBudget = maxBytes - markerBytes;
  // Every UTF-16 code unit encodes to at least 1 UTF-8 byte, so slicing at
  // most [bodyBudget] code units avoids allocating multi-megabyte byte lists.
  final slice = keepTail
      ? _tailSubstring(value, bodyBudget)
      : utf16Prefix(value, bodyBudget);
  final bytes = utf8.encode(slice);
  if (keepTail) {
    var start = math.max(0, bytes.length - bodyBudget);
    while (start < bytes.length && (bytes[start] & 0xC0) == 0x80) {
      start++;
    }
    return '$marker${utf8.decode(bytes.sublist(start), allowMalformed: true)}';
  }
  var end = math.min(bytes.length, bodyBudget);
  while (end > 0 && (bytes[end - 1] & 0xC0) == 0x80) {
    end--;
  }
  if (end > 0 && end < bytes.length && (bytes[end - 1] & 0xC0) == 0xC0) {
    end--;
  }
  return '${utf8.decode(bytes.sublist(0, end), allowMalformed: true)}$marker';
}

/// Bounds a raw tool input/output payload to fit within [maxBytes] while
/// preserving structured keys and bounded heads/tails of large fields instead
/// of discarding the entire object.
Object? _boundStructuredToolPayload(
  Object? payload,
  int maxBytes, {
  required bool keepTail,
}) {
  if (payload == null) return null;
  if (_approximateJsonBytes(payload) <= maxBytes) return payload;
  if (maxBytes < 20) return null;
  if (payload is String) {
    final truncated = _truncateJsonString(
      payload,
      maxBytes,
      keepTail: keepTail,
    );
    return truncated.isEmpty ? const {'_truncated': true} : truncated;
  }
  if (payload is Map) {
    if (payload
        case {
          'type': final String rawType,
          'annotations': {'audience': final List audience},
        }
        when (rawType.toLowerCase() == 'image' ||
                rawType.toLowerCase() == 'resource_link') &&
            audience.isNotEmpty &&
            !audience.contains('user')) {
      // Do not trim away the audience but keep the image or its URI.
      return const {'_truncated': true};
    }
    final result = <String, Object?>{};
    // Reserve space for `{"_truncated":true}` framing overhead.
    var remaining = maxBytes - 20;
    // Retain small scalar metadata fields first (command, path, exitCode, etc.)
    // so key context always survives oversized stdout/content fields.
    final entries = payload.entries.toList(growable: false);
    final scalarFirst = <MapEntry<Object?, Object?>>[];
    final larger = <MapEntry<Object?, Object?>>[];
    for (final entry in entries) {
      final value = entry.value;
      if (value == null ||
          value is num ||
          value is bool ||
          (value is String && value.length <= 256)) {
        scalarFirst.add(entry);
      } else {
        larger.add(entry);
      }
    }
    for (final entry in scalarFirst) {
      final key = entry.key.toString();
      final keyBytes = _jsonStringUtf8ByteLength(key) + 2;
      final valueBytes = _approximateJsonBytes(entry.value);
      if (keyBytes + valueBytes <= remaining) {
        result[key] = entry.value;
        remaining -= keyBytes + valueBytes;
      }
    }
    var remainingLarge = larger.length;
    for (final entry in larger) {
      final key = entry.key.toString();
      final keyBytes = _jsonStringUtf8ByteLength(key) + 2;
      final share = remainingLarge > 0 ? remaining ~/ remainingLarge : 0;
      remainingLarge--;
      final valueBudget = share - keyBytes;
      if (valueBudget <= 8) continue;
      final value = entry.value;
      final Object? boundedValue;
      if (value is String) {
        // A partial base64 image isn't a smaller image. Keep its metadata so
        // a file read can still show the original without retaining junk.
        if (key == 'data' &&
            payload['type'] == 'image' &&
            _approximateJsonBytes(value) > valueBudget) {
          continue;
        }
        final isOutputField = const {
          'stdout',
          'stderr',
          'output',
          'text',
          'content',
        }.contains(key.toLowerCase());
        boundedValue = _truncateJsonString(
          value,
          valueBudget,
          keepTail: keepTail && isOutputField,
        );
      } else {
        boundedValue = _boundStructuredToolPayload(
          value,
          valueBudget,
          keepTail: keepTail,
        );
      }
      if (boundedValue == null) continue;
      final used = keyBytes + _approximateJsonBytes(boundedValue);
      if (used <= remaining) {
        result[key] = boundedValue;
        remaining -= used;
      }
    }
    result['_truncated'] = true;
    if (_approximateJsonBytes(result) <= maxBytes) {
      return Map<String, Object?>.unmodifiable(result);
    }
    return const {'_truncated': true};
  }
  if (payload is List) {
    final result = <Object?>[];
    var remaining = maxBytes - 4;
    final items = keepTail ? payload.reversed : payload;
    for (final item in items) {
      if (remaining <= 16) break;
      final boundedItem = _boundStructuredToolPayload(
        item,
        math.min(remaining - 2, maxBytes ~/ 2),
        keepTail: keepTail,
      );
      if (boundedItem == null) continue;
      final cost = _approximateJsonBytes(boundedItem) + 1;
      if (cost > remaining) break;
      result.add(boundedItem);
      remaining -= cost;
    }
    if (result.isEmpty) return const {'_truncated': true};
    final ordered = keepTail ? result.reversed.toList() : result;
    return List<Object?>.unmodifiable(ordered);
  }
  return const {'_truncated': true};
}

String _truncateJsonString(
  String value,
  int maxJsonBytes, {
  required bool keepTail,
}) {
  if (value.length + 2 <= maxJsonBytes &&
      _jsonStringUtf8ByteLength(value) <= maxJsonBytes) {
    return value;
  }
  var budget = math.max(0, maxJsonBytes - 2);
  while (budget > 3) {
    final candidate = _truncateUtf8String(value, budget, keepTail: keepTail);
    final actual = _jsonStringUtf8ByteLength(candidate);
    if (actual <= maxJsonBytes) return candidate;
    final excess = actual - maxJsonBytes;
    budget = math.max(0, budget - math.max(excess, 4));
  }
  return '';
}

AcpToolStatus _mcpUiStatusForEvent(McpUiToolEvent event) =>
    switch (event.phase) {
      McpUiToolEventPhase.input => AcpToolStatus.inProgress,
      McpUiToolEventPhase.result =>
        event.result?['isError'] == true
            ? AcpToolStatus.failed
            : AcpToolStatus.completed,
      McpUiToolEventPhase.error => AcpToolStatus.failed,
    };

AcpJsonMap? _resolveAcpMergedToolResult(
  McpUiAttachment existing, {
  AcpJsonMap? candidateResult,
  AcpJsonMap? acpResult,
}) {
  // Proxy-backed tool results retain full MCP `structuredContent` and app-only
  // `_meta`. Later ACP `tool_call_update` payloads may carry only a text
  // summary, so never let an ACP completion overwrite an existing proxy
  // result; newer proxy events replace it via `_mergeEventIntoAttachment`.
  if (existing.hasProxyToolResult && existing.toolResult != null) {
    return existing.toolResult;
  }
  return candidateResult ?? acpResult ?? existing.toolResult;
}

List<McpUiAttachment> _mergeToolCallAttachments({
  required List<McpUiAttachment> existing,
  required List<McpUiAttachment> incoming,
  required AcpJsonMap? toolInput,
  required AcpJsonMap? toolResult,
  required bool isCancelled,
}) {
  if (existing.isEmpty) return incoming;
  if (incoming.isEmpty) {
    return List<McpUiAttachment>.unmodifiable([
      for (final item in existing)
        item.copyWith(
          toolInput: toolInput ?? item.toolInput,
          toolResult: _resolveAcpMergedToolResult(item, acpResult: toolResult),
          hasProxyToolResult: item.hasProxyToolResult,
          isCancelled: item.isCancelled || isCancelled,
        ),
    ]);
  }
  final merged = <McpUiAttachment>[];
  final matchedIncoming = <int>{};
  for (final item in existing) {
    final matchIndex = incoming.indexWhere(
      (candidate) => candidate.resourceUri == item.resourceUri,
    );
    if (matchIndex >= 0) {
      matchedIncoming.add(matchIndex);
      final candidate = incoming[matchIndex];
      merged.add(
        item.copyWith(
          title: candidate.title.isNotEmpty ? candidate.title : item.title,
          toolName: item.toolName ?? candidate.toolName,
          toolInput: candidate.toolInput ?? toolInput ?? item.toolInput,
          toolResult: _resolveAcpMergedToolResult(
            item,
            candidateResult: candidate.toolResult,
            acpResult: toolResult,
          ),
          hasProxyToolResult: item.hasProxyToolResult,
          inlineResource: candidate.inlineResource ?? item.inlineResource,
          isCancelled: item.isCancelled || candidate.isCancelled || isCancelled,
          isLegacyUiResource:
              item.serverId == null && candidate.isLegacyUiResource,
          visibility: item.serverId != null
              ? item.visibility
              : candidate.visibility,
          audience: candidate.audience ?? item.audience,
        ),
      );
    } else if (item.serverId != null) {
      merged.add(
        item.copyWith(
          toolInput: toolInput ?? item.toolInput,
          toolResult: _resolveAcpMergedToolResult(item, acpResult: toolResult),
          hasProxyToolResult: item.hasProxyToolResult,
          isCancelled: item.isCancelled || isCancelled,
        ),
      );
    }
  }
  for (var i = 0; i < incoming.length; i++) {
    if (!matchedIncoming.contains(i)) {
      merged.add(incoming[i]);
    }
  }
  return List<McpUiAttachment>.unmodifiable(merged);
}

McpUiAttachment _mergeEventIntoAttachment(
  McpUiAttachment existing,
  McpUiToolEvent event,
  McpUiAttachment? incoming,
) => existing.copyWith(
  resourceUri: incoming?.resourceUri ?? existing.resourceUri,
  title: existing.title.isNotEmpty
      ? existing.title
      : (incoming?.title ?? event.toolName),
  serverId: event.serverId,
  serverName: event.serverName,
  toolName: event.toolName,
  toolInput: event.arguments ?? existing.toolInput,
  toolResult: event.result ?? existing.toolResult,
  hasProxyToolResult: event.result != null || existing.hasProxyToolResult,
  inlineResource: incoming?.inlineResource ?? existing.inlineResource,
  isCancelled:
      existing.isCancelled ||
      event.phase == McpUiToolEventPhase.error ||
      event.result?['isError'] == true,
  isLegacyUiResource: incoming != null
      ? incoming.isLegacyUiResource
      : existing.isLegacyUiResource,
  visibility: event.visibility.isNotEmpty
      ? event.visibility
      : existing.visibility,
  audience: incoming?.audience ?? existing.audience,
);

List<McpUiAttachment> _mergeProxyAttachmentIntoList(
  List<McpUiAttachment> existing,
  McpUiAttachment incoming,
) {
  final result = List<McpUiAttachment>.of(existing);
  final byId = result.indexWhere((item) => item.id == incoming.id);
  if (byId >= 0) {
    final prev = result[byId];
    result[byId] = prev.copyWith(
      resourceUri: incoming.resourceUri,
      serverId: incoming.serverId ?? prev.serverId,
      serverName: incoming.serverName ?? prev.serverName,
      toolName: incoming.toolName ?? prev.toolName,
      toolInput: incoming.toolInput ?? prev.toolInput,
      toolResult: incoming.toolResult ?? prev.toolResult,
      inlineResource: incoming.inlineResource ?? prev.inlineResource,
      isCancelled: prev.isCancelled || incoming.isCancelled,
      isLegacyUiResource: incoming.isLegacyUiResource,
      visibility: incoming.visibility,
      audience: incoming.audience ?? prev.audience,
    );
    return List<McpUiAttachment>.unmodifiable(result);
  }
  final byUri = result.indexWhere(
    (item) => item.resourceUri == incoming.resourceUri,
  );
  if (byUri >= 0) {
    final prev = result[byUri];
    result[byUri] = incoming.copyWith(
      title: prev.title.isNotEmpty ? prev.title : incoming.title,
      toolInput: incoming.toolInput ?? prev.toolInput,
      toolResult: incoming.toolResult ?? prev.toolResult,
      inlineResource: incoming.inlineResource ?? prev.inlineResource,
      isCancelled: prev.isCancelled || incoming.isCancelled,
      audience: incoming.audience ?? prev.audience,
    );
    return List<McpUiAttachment>.unmodifiable(result);
  }
  result.add(incoming);
  return List<McpUiAttachment>.unmodifiable(result);
}

bool _toolCallMatchesName(AcpToolCallEntry entry, String mcpToolName) {
  final target = mcpToolName.trim().toLowerCase();
  if (target.isEmpty) return false;
  final metaToolName = acpMetaToolName(entry.meta);
  final candidates = <String>[
    if (entry.name != null) entry.name!,
    if (entry.title != null) entry.title!,
    ?metaToolName,
  ];
  for (final raw in candidates) {
    final normalized = raw.trim().toLowerCase();
    if (normalized.isEmpty) continue;
    if (normalized == target) return true;
    // Match provider-prefixed MCP tool names such as `mcp__srv__tool`,
    // `srv__tool`, `srv:tool`, `srv/tool`, `srv.tool`, or `Tool: tool`.
    if (normalized.endsWith('__$target') ||
        normalized.endsWith(':$target') ||
        normalized.endsWith('/$target') ||
        normalized.endsWith('.$target') ||
        normalized.endsWith(' $target')) {
      return true;
    }
  }
  return false;
}
