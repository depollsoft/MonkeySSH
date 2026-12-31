/// Presentation-level view models for rendering an Agent Client Protocol (ACP)
/// conversation.
///
/// These models are intentionally decoupled from the ACP wire protocol: they
/// describe *what to draw*, not how the bytes arrived. A controller layer is
/// responsible for mapping ACP notifications onto these immutable models
/// (including merging streamed `tool_call`/`tool_call_update` events by ID).
///
/// Every type here is immutable and value-comparable so that the rendering
/// widgets can rebuild cheaply and in isolation as a conversation streams.
library;

import 'package:equatable/equatable.dart';
import 'package:flutter/foundation.dart';

import '../../domain/models/acp_elicitation_questions.dart';
import '../../domain/models/acp_late_picture.dart';
import '../../domain/models/acp_quota.dart';
import '../../domain/models/mcp_ui.dart';

/// Streaming lifecycle of a piece of assistant content.
enum AcpStreamStatus {
  /// Content is still being appended by the agent.
  streaming,

  /// Content is final; no further chunks are expected.
  complete,
}

/// Severity of a [AcpStatusEntry].
enum AcpStatusSeverity {
  /// Neutral, informational status (e.g. a stop reason).
  info,

  /// A recoverable warning (e.g. an unsupported capability degraded).
  warning,

  /// A failure or error condition.
  error,
}

/// Whether a subagent's work can be stopped from the chat.
enum AcpSubagentStop {
  /// Not working, or the agent does not let the client cancel this child.
  unavailable,

  /// Working and advertising `cancel`.
  available,

  /// A stop was sent and the child has not reported that it stopped.
  stopping,
}

/// A tool call's display-only link to another session, such as a subagent
/// it launched or waits on.
final class AcpSessionLink extends Equatable {
  /// Creates a link to [sessionId].
  const AcpSessionLink({
    required this.sessionId,
    this.title,
    this.role,
    this.liveState,
    this.isSubagent = false,
    this.agentLabel,
    this.agentProviderId,
    this.modelLabel,
  });

  /// The referenced session, for navigation. Shown only when nothing
  /// human-readable names it.
  final String sessionId;

  /// The parent's title for the session, else its description; null when
  /// neither is known.
  final String? title;

  /// The parent's description when it differs from [title].
  final String? role;

  /// Live state confirmed on this connection: `running`, `idle`,
  /// `requires_action` or `unknown`; null when unconfirmed.
  final String? liveState;

  /// Whether this is an announced child with an entry in the transcript.
  final bool isSubagent;

  /// Human-readable agent this linked subagent runs in, when known.
  final String? agentLabel;

  /// Canonical provider or agent identifier for [agentLabel], when known.
  final String? agentProviderId;

  /// Human-readable model this linked subagent uses, when known.
  final String? modelLabel;

  @override
  List<Object?> get props => [
    sessionId,
    title,
    role,
    liveState,
    isSubagent,
    agentLabel,
    agentProviderId,
    modelLabel,
  ];
}

/// A single, ordered item in a rendered ACP conversation timeline.
///
/// The [id] is a stable identifier assigned by the controller layer so that
/// list rendering can key entries and merge streamed updates.
@immutable
sealed class AcpTimelineEntry extends Equatable {
  /// Creates a timeline entry with a stable [id].
  const AcpTimelineEntry({required this.id, this.parentToolCallId});

  /// Stable identifier for this entry within its conversation.
  final String id;

  /// Launching tool call for nested subagent output, when present.
  final String? parentToolCallId;
}

/// A user prompt made up of ordered content parts.
///
/// Part order is significant and must be preserved when rendering: a user may
/// interleave text, images, and file references in a specific sequence.
final class AcpUserPromptEntry extends AcpTimelineEntry {
  /// Creates a user prompt entry from ordered [parts].
  ///
  /// [parts] is defensively wrapped in an unmodifiable list.
  AcpUserPromptEntry({
    required super.id,
    super.parentToolCallId,
    required List<AcpPromptPart> parts,
    this.queued = false,
    this.localMessageId,
    this.startedAt,
  }) : parts = List.unmodifiable(parts);

  /// Whether this prompt is waiting behind an active turn.
  final bool queued;

  /// When this client sent the prompt or saw it arrive live; null for
  /// history.
  final DateTime? startedAt;

  /// Stable queue identifier for a prompt submitted from this device.
  final String? localMessageId;

  /// The ordered content parts of the prompt.
  final List<AcpPromptPart> parts;

  @override
  List<Object?> get props => [id, parts, queued, localMessageId, startedAt];
}

/// A reply to one or more questions within the current turn.
final class AcpQuestionResponseEntry extends AcpTimelineEntry {
  /// Creates a read-only reply in the order the questions were asked.
  AcpQuestionResponseEntry({
    required super.id,
    super.parentToolCallId,
    required this.sentAt,
    required List<AcpQuestionAnswer> answers,
  }) : answers = List.unmodifiable(answers);

  /// Time of the local submission.
  final DateTime sentAt;

  /// Question text, submitted labels or free text, and any notes.
  final List<AcpQuestionAnswer> answers;

  /// Plain text for in-chat search and explicit copy.
  String get displayText => [
    for (final item in answers)
      [item.question, ?item.answer, ?item.note].join('\n'),
  ].join('\n\n');

  @override
  List<Object?> get props => [id, parentToolCallId, sentAt, answers];
}

/// A chunk of assistant Markdown text.
final class AcpAssistantMessageEntry extends AcpTimelineEntry {
  /// Creates an assistant message entry.
  const AcpAssistantMessageEntry({
    required super.id,
    required this.markdown,
    super.parentToolCallId,
    this.status = AcpStreamStatus.complete,
    this.audio = const [],
    this.mcpUiAttachments = const [],
    this.startedAt,
  });

  /// The raw Markdown produced by the assistant.
  final String markdown;

  /// When the message started arriving live; null for history.
  final DateTime? startedAt;

  /// Whether more Markdown is still streaming into this entry.
  final AcpStreamStatus status;

  /// Audio clips in the message, in order, rendered after the Markdown.
  final List<AcpAudioClip> audio;

  /// Interactive MCP App / MCP UI attachments embedded in the message.
  final List<McpUiAttachment> mcpUiAttachments;

  @override
  List<Object?> get props => [
    id,
    parentToolCallId,
    markdown,
    status,
    audio,
    mcpUiAttachments,
    startedAt,
  ];
}

/// A thought / reasoning group emitted by the assistant.
///
/// Thoughts are rendered collapsed by default.
final class AcpThoughtEntry extends AcpTimelineEntry {
  /// Creates a thought entry.
  const AcpThoughtEntry({
    required super.id,
    required this.markdown,
    super.parentToolCallId,
    this.status = AcpStreamStatus.complete,
    this.title,
    this.startedAt,
  });

  /// The reasoning content as Markdown.
  final String markdown;

  /// When the thought started arriving live; null for history.
  final DateTime? startedAt;

  /// Whether the thought is still streaming.
  final AcpStreamStatus status;

  /// Optional short label for the thought group (e.g. `Planning`).
  final String? title;

  @override
  List<Object?> get props => [
    id,
    parentToolCallId,
    markdown,
    status,
    title,
    startedAt,
  ];
}

/// A child’s first running tool (or first queued tool) and concurrent work.
typedef AcpSubagentToolActivity = ({
  AcpToolCall call,
  int additionalCount,
  bool running,
});

/// A nested transcript emitted by a subagent launched from a tool call.
final class AcpSubagentTranscriptEntry extends AcpTimelineEntry {
  /// Creates a nested transcript related to [launchToolCallId].
  AcpSubagentTranscriptEntry({
    required super.id,
    required this.launchToolCallId,
    required List<AcpTimelineEntry> entries,
    super.parentToolCallId,
    this.owner,
    this.sessionId,
    this.toolActivity,
    this.agentLabel,
    this.agentProviderId,
    this.modelLabel,
    String? anchorEntryId,
  }) : anchorEntryId = anchorEntryId ?? owner?.id,
       entries = List.unmodifiable(entries);

  /// The entry that positions this summary in the conversation. This is
  /// the launch, or the first remaining child update if the launch was trimmed.
  final String? anchorEntryId;

  /// ACP workspace used by this agent's relative paths and terminals.
  final String? sessionId;

  /// Confirmed work shown beneath this subagent's summary.
  final AcpSubagentToolActivity? toolActivity;

  /// Human-readable agent this subagent is running in (for example `Codex`
  /// or `Claude Code`), when known.
  final String? agentLabel;

  /// Canonical provider or agent identifier used to pick the brand icon for
  /// [agentLabel], when known.
  final String? agentProviderId;

  /// Human-readable model this subagent is using (for example `GPT-5.4` or
  /// `Claude Haiku 4.5`), when known.
  final String? modelLabel;

  /// Tool call that launched the subagent.
  final String launchToolCallId;

  /// The announcement or tool call that names and opens this group.
  final AcpTimelineEntry? owner;

  /// All original entries, including the owner, in reading order.
  Iterable<AcpTimelineEntry> get allEntries sync* {
    if (owner case final entry?) yield entry;
    yield* entries;
  }

  /// Stable input to the virtualized thread inside this window.
  late final List<AcpTimelineEntry> windowEntries = List.unmodifiable(
    allEntries,
  );

  /// Name shared by the transcript, switcher, and window title.
  String get title => switch (owner) {
    AcpToolCallEntry(:final toolCall) => toolCall.reason ?? toolCall.title,
    AcpStatusEntry(:final message) => message,
    _ => 'Subagent',
  };

  /// Secondary description or role for this subagent, when distinct from
  /// [title].
  String? get description => switch (owner) {
    AcpStatusEntry(subagentDescription: final text?)
        when text.trim().isNotEmpty && text.trim() != title.trim() =>
      text.trim(),
    _ => null,
  };

  /// Last reported state, or a count when the provider supplied no state.
  String get statusLabel => switch (owner) {
    AcpToolCallEntry(:final toolCall) => switch (toolCall.status) {
      AcpToolStatus.pending => 'Queued',
      AcpToolStatus.running => 'Running',
      AcpToolStatus.paused => 'Paused',
      AcpToolStatus.completed => 'Completed',
      AcpToolStatus.failed => 'Failed',
      AcpToolStatus.cancelled => 'Cancelled',
    },
    AcpStatusEntry(subagentStatus: final status?) => status,
    _ when entries.isEmpty => 'No updates',
    _ => '${entries.length} ${entries.length == 1 ? 'update' : 'updates'}',
  };

  /// Ordered nested assistant/thought/tool updates.
  final List<AcpTimelineEntry> entries;

  @override
  List<Object?> get props => [
    id,
    parentToolCallId,
    launchToolCallId,
    anchorEntryId,
    owner,
    entries,
    sessionId,
    toolActivity,
    agentLabel,
    agentProviderId,
    modelLabel,
  ];
}

/// Subagent windows in launch order, including nested delegations.
Iterable<AcpSubagentTranscriptEntry> acpSubagents(
  Iterable<AcpTimelineEntry> entries,
) sync* {
  for (final agent in entries.whereType<AcpSubagentTranscriptEntry>()) {
    yield agent;
    yield* acpSubagents(agent.entries);
  }
}

/// The tool calls in [entries] by [AcpToolCall.id], including those inside
/// subagent transcripts.
Map<String, AcpToolCall> acpToolCallsById(Iterable<AcpTimelineEntry> entries) {
  final calls = <String, AcpToolCall>{};
  void collect(Iterable<AcpTimelineEntry> source) {
    for (final entry in source) {
      switch (entry) {
        case AcpToolCallEntry(:final toolCall):
          calls[toolCall.id] = toolCall;
        case AcpSubagentTranscriptEntry():
          collect(entry.allEntries);
        default:
          break;
      }
    }
  }

  collect(entries);
  return calls;
}

/// A plan / task list emitted by the assistant.
final class AcpPlanEntry extends AcpTimelineEntry {
  /// Creates a plan entry.
  const AcpPlanEntry({
    required super.id,
    required this.plan,
    super.parentToolCallId,
    this.updateSequence = 0,
  });

  /// The plan to render.
  final AcpPlan plan;

  /// Monotonic update order used to pick the most recently updated plan when
  /// multiple plans exist in the same conversation.
  final int updateSequence;

  @override
  List<Object?> get props => [id, plan, updateSequence];
}

/// A tool call and its (possibly merged) updates.
final class AcpToolCallEntry extends AcpTimelineEntry {
  /// Creates a tool call entry.
  const AcpToolCallEntry({
    required super.id,
    required this.toolCall,
    super.parentToolCallId,
    this.isSubagent = false,
    this.sessionId,
  });

  /// The merged state of the tool call.
  final AcpToolCall toolCall;

  /// Owning standard child session for terminal content.
  final String? sessionId;

  /// Whether this tool launches a nested subagent transcript.
  final bool isSubagent;

  @override
  List<Object?> get props => [
    id,
    parentToolCallId,
    toolCall,
    isSubagent,
    sessionId,
  ];
}

/// A usage / context-window update.
final class AcpUsageEntry extends AcpTimelineEntry {
  /// Creates a usage entry.
  const AcpUsageEntry({required super.id, required this.usage});

  /// The usage metrics to render.
  final AcpUsage usage;

  @override
  List<Object?> get props => [id, usage];
}

/// The row of a message between sessions in the other session's transcript.
@immutable
class AcpLinkedMessage extends Equatable {
  /// Creates a link to [entryId] in the subagent transcript [groupId].
  const AcpLinkedMessage({
    required this.groupId,
    required this.entryId,
    required this.sessionName,
  });

  /// The [AcpSubagentTranscriptEntry.launchToolCallId] of the other session.
  final String groupId;

  /// The [AcpTimelineEntry.id] of the row there.
  final String entryId;

  /// What the chat calls the other session.
  final String sessionName;

  @override
  List<Object?> get props => [groupId, entryId, sessionName];
}

/// A status, stop-reason, or error entry.
final class AcpStatusEntry extends AcpTimelineEntry {
  /// Creates a status entry.
  const AcpStatusEntry({
    required super.id,
    required this.message,
    super.parentToolCallId,
    this.groupId,
    this.subagentStatus,
    this.subagentDescription,
    this.body,
    this.severity = AcpStatusSeverity.info,
    this.detail,
    this.limit,
    this.linkedMessage,
    this.stop = AcpSubagentStop.unavailable,
  });

  /// Short state label on a child-session announcement.
  final String? subagentStatus;

  /// Secondary summary or role on a child-session announcement.
  final String? subagentDescription;

  /// Group receiving child-session output.
  final String? groupId;

  /// Whether the subagent this entry announces can be stopped.
  final AcpSubagentStop stop;

  /// Expandable user-visible content for this activity.
  final AcpAssistantMessageEntry? body;

  /// A short, human-readable status message.
  final String message;

  /// The severity of the status.
  final AcpStatusSeverity severity;

  /// Optional secondary detail line.
  final String? detail;

  /// The usage limit this error is about, when the agent reported one.
  final AcpReachedLimit? limit;

  /// Where a subagent's transcript holds this message, when the agent linked
  /// the two.
  final AcpLinkedMessage? linkedMessage;

  @override
  List<Object?> get props => [
    id,
    parentToolCallId,
    message,
    severity,
    detail,
    limit,
    linkedMessage,
    groupId,
    subagentStatus,
    subagentDescription,
    body,
    stop,
  ];
}

/// A subtle chat-log marker noting that the active model changed between turns.
final class AcpModelChangeEntry extends AcpTimelineEntry {
  /// Creates a model-change entry.
  const AcpModelChangeEntry({
    required super.id,
    required this.previousModelLabel,
    required this.modelLabel,
    this.changedAt,
  });

  /// Display label of the model used before the change.
  final String previousModelLabel;

  /// Display label of the model used after the change.
  final String modelLabel;

  /// When the model transition occurred live, if known.
  final DateTime? changedAt;

  /// Compact transition label shown in the transcript (`model1 → model2`).
  String get displayText => '$previousModelLabel → $modelLabel';

  @override
  List<Object?> get props => [id, previousModelLabel, modelLabel, changedAt];
}

/// An inline interactive miniature terminal launched directly from the
/// composer with a leading `!` command.
final class AcpInlineTerminalEntry extends AcpTimelineEntry {
  /// Creates an inline terminal entry.
  const AcpInlineTerminalEntry({
    required super.id,
    required this.command,
    this.sendToAgent = true,
    this.output,
    this.cwd,
    this.startedAt,
  });

  /// Whether the command sends its completed output to the agent.
  final bool sendToAgent;

  /// Rendered output of a finished run for in-chat search.
  final String? output;

  /// The prefix entered in the composer.
  String get prefix => sendToAgent ? '!' : '!!';

  /// The shell command launched in this terminal (never logged).
  final String command;

  /// Optional working directory where the command was launched (never logged).
  final String? cwd;

  /// When the user launched the command.
  final DateTime? startedAt;

  @override
  List<Object?> get props => [id, command, sendToAgent, cwd, startedAt, output];
}

/// A single, ordered part of a user prompt.
@immutable
sealed class AcpPromptPart extends Equatable {
  /// Const base constructor.
  const AcpPromptPart();
}

/// A plain-text part of a user prompt.
final class AcpTextPart extends AcpPromptPart {
  /// Creates a text part.
  const AcpTextPart(this.text);

  /// The literal text.
  final String text;

  @override
  List<Object?> get props => [text];
}

/// An image part of a user prompt, shown inline.
final class AcpImagePart extends AcpPromptPart {
  /// Creates an image part.
  const AcpImagePart(this.image);

  /// The image to render.
  final AcpImageContent image;

  @override
  List<Object?> get props => [image];
}

/// An audio part of a user prompt, shown as a compact player.
final class AcpAudioPart extends AcpPromptPart {
  /// Creates an audio part.
  const AcpAudioPart(this.clip);

  /// The audio clip to render.
  final AcpAudioClip clip;

  @override
  List<Object?> get props => [clip];
}

/// A file / resource-link part of a user prompt, shown as a chip.
final class AcpResourcePart extends AcpPromptPart {
  /// Creates a resource part.
  const AcpResourcePart(this.resource);

  /// The resource reference to render.
  final AcpResourceRef resource;

  @override
  List<Object?> get props => [resource];
}

/// How an [AcpImageContent] should be resolved to displayable bytes.
enum AcpImageSourceKind {
  /// The image bytes are already in memory.
  bytes,

  /// The image is a `data:` URI.
  dataUri,

  /// The image is a `file:` URI on the device/remote.
  fileUri,

  /// The image is an `http`/`https` URI that requires an explicit resolver.
  networkUri,

  /// The host sends the image after the words around it.
  latePicture,
}

/// An image referenced by a prompt or embedded in assistant Markdown.
///
/// An image carries at least one of [bytes], [dataUri], or [uri]. Network URIs
/// are never fetched automatically; callers must provide a resolver.
@immutable
class AcpImageContent extends Equatable {
  /// Creates image content from in-memory [bytes], encoded [dataUri], or a [uri].
  ///
  /// [bytes], when provided, is defensively cloned and stored privately so the
  /// model's published state cannot be mutated by the caller after
  /// construction. The public [bytes] getter returns an unmodifiable view.
  AcpImageContent({
    Uint8List? bytes,
    this.uri,
    this.dataUri,
    this.latePicture,
    this.mimeType,
    this.label,
    this.decodeWidth,
    this.decodeHeight,
  }) : _bytes = bytes == null ? null : Uint8List.fromList(bytes),
       assert(
         bytes != null || dataUri != null || uri != null || latePicture != null,
         'AcpImageContent requires bytes, a data URI, or a URI',
       );

  // Privately owned clone; never handed out directly.
  final Uint8List? _bytes;

  /// The raw, already-decoded image bytes, when available in memory.
  ///
  /// Returns an unmodifiable view: attempts to mutate it (e.g. `bytes[0] = x`)
  /// throw, so published state stays immutable.
  Uint8List? get bytes => _bytes?.asUnmodifiableView();

  /// Encoded inline image data, decoded by the image widget off the UI isolate
  /// for large payloads. [uri] remains available as a fallback.
  final String? dataUri;

  /// The image that the host sends after the words, in place of [dataUri].
  final AcpLatePicture? latePicture;

  /// The image URI (`data:`, `file:`, `http:`/`https:`), when not in memory.
  final String? uri;

  /// The MIME type, if known (e.g. `image/png`).
  final String? mimeType;

  /// An accessible label describing the image, used for semantics.
  final String? label;

  /// Optional decode-width hint (in pixels) to bound memory usage.
  final int? decodeWidth;

  /// Optional decode-height hint (in pixels) to bound memory usage.
  final int? decodeHeight;

  /// Classifies how this image must be resolved for display.
  AcpImageSourceKind get sourceKind {
    if (_bytes != null) {
      return AcpImageSourceKind.bytes;
    }
    if (latePicture != null) return AcpImageSourceKind.latePicture;
    final value = dataUri ?? uri ?? '';
    if (value.startsWith('data:')) {
      return AcpImageSourceKind.dataUri;
    }
    if (value.startsWith('file:')) {
      return AcpImageSourceKind.fileUri;
    }
    return AcpImageSourceKind.networkUri;
  }

  @override
  List<Object?> get props => [
    _bytes,
    dataUri,
    latePicture,
    uri,
    mimeType,
    label,
    decodeWidth,
    decodeHeight,
  ];
}

/// An inline ACP audio clip.
///
/// [data] keeps a reference to the base64 payload already retained by the
/// domain timeline; it is decoded only when the user starts playback. Clips
/// whose decoded size exceeds the playback ceiling carry no [data] and render
/// as a non-playable placeholder.
@immutable
class AcpAudioClip extends Equatable {
  /// Creates an audio clip.
  const AcpAudioClip({this.data, this.mimeType, this.sizeBytes, this.label});

  /// Base64-encoded audio, or null when the clip is unavailable for playback.
  final String? data;

  /// The audio MIME type, if known (e.g. `audio/mpeg`).
  final String? mimeType;

  /// Estimated decoded size in bytes, if known.
  final int? sizeBytes;

  /// An accessible label describing the clip.
  final String? label;

  /// Whether the clip carries a bounded payload that can be played or saved.
  bool get isPlayable => data?.isNotEmpty ?? false;

  @override
  List<Object?> get props => [data, mimeType, sizeBytes, label];
}

/// An icon an agent sent with a resource link, and whether it was drawn for a
/// dark background. A null [dark] suits both.
typedef AcpResourceIcon = ({AcpImageContent image, bool? dark});

/// A reference to a file or resource, rendered as a chip.
@immutable
class AcpResourceRef extends Equatable {
  /// Creates a resource reference.
  const AcpResourceRef({
    required this.uri,
    this.name,
    this.mimeType,
    this.sizeBytes,
    this.text,
    this.icons = const [],
  });

  /// The resource URI or path.
  final String uri;

  /// Optional display name; falls back to the URI's final segment.
  final String? name;

  /// The MIME type, if known.
  final String? mimeType;

  /// The size in bytes, if known.
  final int? sizeBytes;

  /// Bounded text the agent embedded for this resource, when it sent the
  /// contents inline instead of a link. Viewable without opening [uri].
  final String? text;

  /// Icons for this resource, all of them inline images.
  final List<AcpResourceIcon> icons;

  /// The icon to draw on a [dark] or light background, or null when the agent
  /// sent none for it.
  AcpImageContent? iconFor({required bool dark}) {
    AcpImageContent? any;
    for (final icon in icons) {
      if (icon.dark == dark) return icon.image;
      if (icon.dark == null) any ??= icon.image;
    }
    return any;
  }

  /// The name to display for this resource.
  String get displayName {
    final explicit = name;
    if (explicit != null && explicit.isNotEmpty) {
      return explicit;
    }
    final trimmed = uri.endsWith('/') ? uri.substring(0, uri.length - 1) : uri;
    final slash = trimmed.lastIndexOf('/');
    final segment = slash >= 0 ? trimmed.substring(slash + 1) : trimmed;
    return segment.isEmpty ? uri : segment;
  }

  @override
  List<Object?> get props => [uri, name, mimeType, sizeBytes, text, icons];
}

/// Lifecycle status of an ACP tool call.
enum AcpToolStatus {
  /// The tool call has been requested but not started.
  pending,

  /// The tool call is currently executing.
  running,

  /// The tool call started and is suspended until resumed (ACP v2).
  paused,

  /// The tool call finished successfully.
  completed,

  /// The tool call finished with an error.
  failed,

  /// The tool call was cancelled.
  cancelled,
}

/// Coarse category of a tool call, used to pick an icon.
enum AcpToolKind {
  /// Reads a file or resource.
  read,

  /// Edits or writes a file.
  edit,

  /// Deletes a file or resource.
  delete,

  /// Moves or renames a file.
  move,

  /// Searches content.
  search,

  /// Executes a command or process.
  execute,

  /// Fetches remote content.
  fetch,

  /// Reasons or thinks.
  think,

  /// Switches the session mode.
  switchMode,

  /// Any other or unknown tool.
  other,
}

/// A file location referenced by a tool call.
@immutable
class AcpToolLocation extends Equatable {
  /// Creates a tool location.
  const AcpToolLocation({required this.path, this.line});

  /// The file path.
  final String path;

  /// The optional 1-based line number.
  final int? line;

  @override
  List<Object?> get props => [path, line];
}

/// One structured file-level change in an ACP v2 [AcpDiff].
@immutable
final class AcpDiffChange extends Equatable {
  /// Creates a structured file-change descriptor.
  const AcpDiffChange({
    required this.operation,
    required this.path,
    this.oldPath,
    this.fileType,
    this.mimeType,
  });

  /// Change operation: `add`, `modify`, `delete`, `move`, `copy`, or future.
  final String operation;

  /// Target file path (never logged).
  final String path;

  /// Previous file path for `move` or `copy` operations (never logged).
  final String? oldPath;

  /// Optional file type (`text`, `binary`, `directory`, `symlink`).
  final String? fileType;

  /// Optional MIME type.
  final String? mimeType;

  @override
  List<Object?> get props => [operation, path, oldPath, fileType, mimeType];
}

/// A unified-diff or structured file-change diff produced by a tool call.
@immutable
class AcpDiff extends Equatable {
  /// Creates a diff with an already-formatted unified diff string.
  const AcpDiff({
    required this.path,
    required String unifiedDiff,
    this.oldText,
    this.newText,
    this.changes = const <AcpDiffChange>[],
    this.patchFormat,
  }) : _unifiedDiff = unifiedDiff,
       _computeUnifiedDiff = null,
       _computeLineCounts = null;

  /// Creates a diff whose unified diff text is formatted lazily on first read.
  ///
  /// Avoids running Myers diff and hunk formatting on the UI isolate for
  /// collapsed or offscreen tool cards while keeping [unifiedDiff] identical
  /// whenever expanded, searched, copied, or exported.
  const AcpDiff.lazy({
    required this.path,
    required String Function() computeUnifiedDiff,
    ({int added, int removed}) Function()? computeLineCounts,
    this.oldText,
    this.newText,
    this.changes = const <AcpDiffChange>[],
    this.patchFormat,
  }) : _unifiedDiff = null,
       _computeUnifiedDiff = computeUnifiedDiff,
       _computeLineCounts = computeLineCounts;

  static final Expando<String> _resolvedUnifiedDiffs = Expando<String>(
    'AcpDiff unifiedDiff',
  );
  static final Expando<({int added, int removed})> _resolvedLineCounts =
      Expando<({int added, int removed})>('AcpDiff lineCounts');

  /// The path the diff applies to.
  final String path;

  final String? _unifiedDiff;
  final String Function()? _computeUnifiedDiff;
  final ({int added, int removed}) Function()? _computeLineCounts;

  /// The pre-formatted unified diff text (with `+`/`-`/context lines).
  String get unifiedDiff =>
      _unifiedDiff ?? (_resolvedUnifiedDiffs[this] ??= _computeUnifiedDiff!());

  /// Fast line-change counts computed without formatting unified diff hunks,
  /// when this diff was constructed with [AcpDiff.lazy].
  ({int added, int removed})? get fastLineCounts {
    final compute = _computeLineCounts;
    if (compute == null) return null;
    return _resolvedLineCounts[this] ??= compute();
  }

  /// The original text, when available.
  final String? oldText;

  /// The updated text, when available.
  final String? newText;

  /// Structured file-level changes (ACP v2), empty for v1 diffs.
  final List<AcpDiffChange> changes;

  /// Optional patch format discriminator (for example `git_patch`).
  final String? patchFormat;

  /// Whether this diff carries textual patch lines (or computes them lazily).
  bool get hasPatch =>
      _computeUnifiedDiff != null ||
      (_unifiedDiff != null && _unifiedDiff.trim().isNotEmpty);

  /// Whether this diff is a patchless ACP v2 file-change summary (for example
  /// binary, delete, move, copy, or symlink without textual hunks).
  bool get isPatchless => !hasPatch && changes.isNotEmpty;

  @override
  List<Object?> get props => _unifiedDiff != null
      ? [path, _unifiedDiff, oldText, newText, changes, patchFormat]
      : [path, oldText, newText, changes, patchFormat];
}

/// Presentation snapshot of an ACP v2 agent-owned display terminal attached
/// to a tool call.
@immutable
final class AcpDisplayTerminal extends Equatable {
  /// Creates a display terminal snapshot.
  const AcpDisplayTerminal({
    required this.terminalId,
    this.command,
    this.cwd,
    this.output = '',
    this.outputTruncated = false,
    this.exited = false,
    this.exitCode,
    this.signal,
    this.canCancel = false,
  });

  /// Agent-assigned terminal identifier.
  final String terminalId;

  /// Command line executed in this terminal (never logged).
  final String? command;

  /// Working directory for the command, when reported (never logged).
  final String? cwd;

  /// Bounded decoded terminal output (never logged).
  final String output;

  /// Whether earlier output was dropped to stay within memory limits.
  final bool outputTruncated;

  /// Whether the terminal process has exited.
  final bool exited;

  /// Process exit code, when exited.
  final int? exitCode;

  /// Termination signal name, when exited via signal.
  final String? signal;

  /// Whether the agent allows cancelling this terminal via `terminal/cancel`.
  final bool canCancel;

  @override
  List<Object?> get props => [
    terminalId,
    command,
    cwd,
    output,
    outputTruncated,
    exited,
    exitCode,
    signal,
    canCancel,
  ];
}

/// Typed, structured presentation payload for an [AcpToolCall].
@immutable
sealed class AcpToolPresentation extends Equatable {
  /// Creates a tool presentation.
  const AcpToolPresentation();
}

/// Shell / command execution tool presentation (e.g. Bash, shell, run_command).
final class AcpCommandToolPresentation extends AcpToolPresentation {
  /// Creates a command tool presentation.
  const AcpCommandToolPresentation({
    this.command,
    this.cwd,
    this.description,
    this.terminalId,
    this.streamedOutput,
    this.stdout,
    this.stderr,
    this.exitCode,
    this.signal,
    this.exited = false,
    this.interrupted = false,
    this.isLiveOutput = false,
    this.outputTruncated = false,
    this.runsInBackground = false,
    this.outputPath,
    this.canCancel = false,
  });

  /// Command line executed by the tool (never logged).
  final String? command;

  /// Working directory for the command, when reported (never logged).
  final String? cwd;

  /// Short human-readable intent/description supplied alongside the command.
  final String? description;

  /// Terminal identifier when backed by a client or agent terminal stream.
  final String? terminalId;

  /// Incremental output streamed via `_meta.terminal_output` or live updates
  /// (never logged).
  final String? streamedOutput;

  /// Standard output reported by the tool (never logged).
  final String? stdout;

  /// Standard error reported by the tool (never logged).
  final String? stderr;

  /// Process exit code, when reported.
  final int? exitCode;

  /// Termination signal name, when reported.
  final String? signal;

  /// Whether the backing command or display terminal has exited.
  final bool exited;

  /// Whether the command was interrupted.
  final bool interrupted;

  /// Whether output is actively streaming.
  final bool isLiveOutput;

  /// Whether earlier output was dropped to stay within memory limits.
  final bool outputTruncated;

  /// Whether the agent moved the command to the background, so it can run
  /// on after its call completes.
  final bool runsInBackground;

  /// Remote file a background command writes its output to (never logged).
  final String? outputPath;

  /// Whether the backing ACP v2 display terminal advertises `cancel`.
  final bool canCancel;

  static final RegExp _ansiEscape = RegExp(
    '\x1B\\[[0-?]*[ -/]*[@-~]'
    '|\x1B\\][^\x07\x1B]*(?:\x07|\x1B\\\\)'
    '|\x1B[ -/]*[0-Z\\\\-~]',
  );

  /// Plain text for comparing command output without changing its display.
  static String normalizeForComparison(String value) =>
      value.replaceAll(_ansiEscape, '').replaceAll('\r\n', '\n').trim();

  /// Primary output text when rendering a single terminal pane.
  ///
  /// Preserves the live [streamedOutput] transcript and appends distinct final
  /// [stdout] received on completion, deduplicating repeated results.
  String? get primaryOutput {
    final stream = streamedOutput;
    final finalOut = stdout;
    final hasStream = stream != null && stream.isNotEmpty;
    final hasFinal = finalOut != null && finalOut.isNotEmpty;
    if (!hasStream && !hasFinal) return null;
    if (!hasStream) return finalOut;
    if (!hasFinal) return stream;

    final plainStream = normalizeForComparison(stream);
    final plainFinal = normalizeForComparison(finalOut);
    if (plainFinal.isEmpty ||
        plainStream == plainFinal ||
        plainStream.contains(plainFinal)) {
      return stream;
    }
    if (plainStream.isEmpty) return finalOut;
    if (plainFinal.startsWith(plainStream)) {
      if (!stream.contains('\x1B') || finalOut.contains('\x1B')) {
        return finalOut;
      }
      final suffix = plainFinal
          .substring(plainStream.length)
          .replaceFirst(RegExp(r'^\n+'), '');
      if (suffix.isEmpty) return stream;
      final separator = stream.endsWith('\n') ? '' : '\n';
      return '$stream$separator$suffix';
    }
    if (plainFinal.contains(plainStream)) {
      return finalOut;
    }
    final separator = stream.endsWith('\n') ? '' : '\n';
    return '$stream$separator$finalOut';
  }

  @override
  List<Object?> get props => [
    command,
    cwd,
    description,
    terminalId,
    streamedOutput,
    stdout,
    stderr,
    exitCode,
    signal,
    exited,
    interrupted,
    isLiveOutput,
    outputTruncated,
    runsInBackground,
    outputPath,
    canCancel,
  ];
}

/// File edit / write / patch tool presentation.
final class AcpEditToolPresentation extends AcpToolPresentation {
  /// Creates an edit tool presentation.
  AcpEditToolPresentation({
    required List<AcpDiff> diffs,
    this.textBeforeDiffs = '',
    this.addedLines = 0,
    this.removedLines = 0,
    this.isNewFile = false,
    this.filePath,
  }) : diffs = List.unmodifiable(diffs);

  /// Unified diffs associated with this edit.
  final List<AcpDiff> diffs;

  /// What the tool printed before [diffs], or empty.
  final String textBeforeDiffs;

  /// Total added lines across [diffs].
  final int addedLines;

  /// Total removed lines across [diffs].
  final int removedLines;

  /// Whether this edit creates a new file.
  final bool isNewFile;

  /// Primary target file path, when known (never logged).
  final String? filePath;

  @override
  List<Object?> get props => [
    diffs,
    textBeforeDiffs,
    addedLines,
    removedLines,
    isNewFile,
    filePath,
  ];
}

/// File read / view tool presentation.
final class AcpReadToolPresentation extends AcpToolPresentation {
  /// Creates a read tool presentation.
  const AcpReadToolPresentation({
    this.filePath,
    this.startLine,
    this.endLine,
    this.totalLines,
    this.language,
    this.content,
    this.truncated = false,
  });

  /// File path being read (never logged).
  final String? filePath;

  /// First 1-based line shown, when known.
  final int? startLine;

  /// Last 1-based line shown, when known.
  final int? endLine;

  /// Total line count, when known.
  final int? totalLines;

  /// Highlight language identifier derived from [filePath], if any.
  final String? language;

  /// Bounded file text returned by the read (never logged).
  final String? content;

  /// Whether [content] was truncated.
  final bool truncated;

  @override
  List<Object?> get props => [
    filePath,
    startLine,
    endLine,
    totalLines,
    language,
    content,
    truncated,
  ];
}

/// One search result match row for [AcpSearchToolPresentation].
@immutable
final class AcpSearchMatch extends Equatable {
  /// Creates a search match.
  const AcpSearchMatch({required this.path, this.line, this.preview});

  /// Matched file path (never logged).
  final String path;

  /// Optional 1-based line number of the match.
  final int? line;

  /// Optional matching line preview text (never logged).
  final String? preview;

  @override
  List<Object?> get props => [path, line, preview];
}

/// Code or file search tool presentation (Grep, Glob, ripgrep, find_files).
final class AcpSearchToolPresentation extends AcpToolPresentation {
  /// Creates a search tool presentation.
  AcpSearchToolPresentation({
    this.pattern,
    this.scopePath,
    this.glob,
    this.mode,
    List<AcpSearchMatch> matches = const [],
    this.totalMatchCount,
    this.truncated = false,
  }) : matches = List.unmodifiable(matches);

  /// Search pattern or query (never logged).
  final String? pattern;

  /// Directory or path searched (never logged).
  final String? scopePath;

  /// Optional file glob/include filter.
  final String? glob;

  /// Optional search mode (e.g. `files_with_matches`, `content`).
  final String? mode;

  /// Structured file/line matches.
  final List<AcpSearchMatch> matches;

  /// Total reported or parsed match count.
  final int? totalMatchCount;

  /// Whether results were truncated.
  final bool truncated;

  @override
  List<Object?> get props => [
    pattern,
    scopePath,
    glob,
    mode,
    matches,
    totalMatchCount,
    truncated,
  ];
}

/// Web fetch or web search tool presentation.
final class AcpFetchToolPresentation extends AcpToolPresentation {
  /// Creates a fetch tool presentation.
  const AcpFetchToolPresentation({
    this.url,
    this.host,
    this.query,
    this.prompt,
    this.content,
    this.isMarkdown = false,
  });

  /// Target URL, when applicable (never logged).
  final String? url;

  /// Hostname extracted from [url], when available.
  final String? host;

  /// Search query, when applicable (never logged).
  final String? query;

  /// Extraction prompt, when supplied (never logged).
  final String? prompt;

  /// Bounded fetched content (never logged).
  final String? content;

  /// Whether [content] looks like Markdown.
  final bool isMarkdown;

  @override
  List<Object?> get props => [url, host, query, prompt, content, isMarkdown];
}

/// One sub-operation within an [AcpBatchToolPresentation].
@immutable
final class AcpBatchToolItem extends Equatable {
  /// Creates a batched sub-operation item.
  const AcpBatchToolItem({
    required this.tool,
    this.status = AcpToolStatus.pending,
    this.subject,
    this.detail,
  });

  /// Sub-operation tool name.
  final String tool;

  /// Sub-operation status.
  final AcpToolStatus status;

  /// Compact one-line target/argument summary (never logged).
  final String? subject;

  /// Compact result/error detail (never logged).
  final String? detail;

  @override
  List<Object?> get props => [tool, status, subject, detail];
}

/// Batched multi-operation tool progress presentation.
final class AcpBatchToolPresentation extends AcpToolPresentation {
  /// Creates a batched tool presentation.
  AcpBatchToolPresentation({
    required List<AcpBatchToolItem> items,
    this.summary,
    this.error,
  }) : items = List.unmodifiable(items);

  /// Ordered sub-operations in the batch.
  final List<AcpBatchToolItem> items;

  /// Optional top-level message/summary.
  final String? summary;

  /// Optional top-level error message.
  final String? error;

  /// Number of sub-operations currently completed.
  int get completedCount =>
      items.where((item) => item.status == AcpToolStatus.completed).length;

  @override
  List<Object?> get props => [items, summary, error];
}

/// One structured parameter or result field in [AcpStructuredToolPresentation].
@immutable
final class AcpToolField extends Equatable {
  /// Creates a structured tool field.
  const AcpToolField({
    required this.key,
    required this.value,
    this.isPath = false,
    this.isMultiline = false,
  });

  /// Field key name.
  final String key;

  /// Formatted field value (never logged).
  final String value;

  /// Whether [value] represents a file path or URI.
  final bool isPath;

  /// Whether [value] spans multiple lines.
  final bool isMultiline;

  @override
  List<Object?> get props => [key, value, isPath, isMultiline];
}

/// Generic / MCP / other tool presentation with structured key-value inputs
/// and typed output.
final class AcpStructuredToolPresentation extends AcpToolPresentation {
  /// Creates a structured generic tool presentation.
  AcpStructuredToolPresentation({
    List<AcpToolField> inputs = const [],
    this.outputText,
    this.outputIsMarkdown = false,
    this.outputIsJson = false,
    List<AcpToolField> outputFields = const [],
  }) : inputs = List.unmodifiable(inputs),
       outputFields = List.unmodifiable(outputFields);

  /// Structured input parameters.
  final List<AcpToolField> inputs;

  /// Bounded output text (never logged).
  final String? outputText;

  /// Whether [outputText] should render as Markdown.
  final bool outputIsMarkdown;

  /// Whether [outputText] is structured JSON/YAML data.
  final bool outputIsJson;

  /// Structured key-value output fields when the output is a flat map.
  final List<AcpToolField> outputFields;

  @override
  List<Object?> get props => [
    inputs,
    outputText,
    outputIsMarkdown,
    outputIsJson,
    outputFields,
  ];
}

/// A tool call and its merged state.
@immutable
class AcpToolCall extends Equatable {
  /// Creates a tool call.
  ///
  /// [locations] and [diffs] are defensively wrapped in unmodifiable lists.
  AcpToolCall({
    required this.id,
    required this.title,
    this.kind = AcpToolKind.other,
    this.status = AcpToolStatus.pending,
    this.rawInput,
    this.rawOutput,
    this.rawOutputIsStructured = false,
    this.name,
    this.subject,
    this.reason,
    this.startedAt,
    this.updatedAt,
    this.completedAt,
    this.isStreaming = false,
    this.backgroundStatusLabel,
    this.canCancel = false,
    this.presentation,
    List<AcpToolLocation> locations = const [],
    List<AcpDiff> diffs = const [],
    List<AcpImageContent> images = const [],
    List<AcpAudioClip> audio = const [],
    List<AcpResourceRef> resources = const [],
    List<McpUiAttachment> mcpUiAttachments = const [],
    List<String> terminalIds = const [],
    List<AcpDisplayTerminal> displayTerminals = const [],
    this.omittedTerminalCount = 0,
    List<AcpSessionLink> sessionLinks = const [],
  }) : sessionLinks = List.unmodifiable(sessionLinks),
       locations = List.unmodifiable(locations),
       diffs = List.unmodifiable(diffs),
       images = List.unmodifiable(images),
       audio = List.unmodifiable(audio),
       resources = List.unmodifiable(resources),
       mcpUiAttachments = List.unmodifiable(mcpUiAttachments),
       terminalIds = List.unmodifiable(terminalIds),
       displayTerminals = List.unmodifiable(displayTerminals);

  /// The tool-call identifier used to merge updates.
  final String id;

  /// A short, human-readable title (e.g. `Read pubspec.yaml`).
  final String title;

  /// The category of tool.
  final AcpToolKind kind;

  /// The current lifecycle status.
  final AcpToolStatus status;

  /// The tool input, pre-formatted for display (never logged).
  final String? rawInput;

  /// The tool output, pre-formatted for display (never logged).
  final String? rawOutput;

  /// Whether [rawOutput] is structured YAML-like data rather than Markdown.
  final bool rawOutputIsStructured;

  /// Machine-readable tool name, such as `Bash`, when the agent sends one.
  final String? name;

  /// Concise single-line subject (command, path, search pattern, URL) extracted
  /// from structured tool data (never logged).
  final String? subject;

  /// Optional host- or tool-provided human-readable reason or intent for
  /// invoking this tool call (never logged).
  final String? reason;

  /// When this tool call was first observed active live, or `null` for
  /// replayed history without live timing.
  final DateTime? startedAt;

  /// When this tool call last received a live update, or `null` for replay.
  final DateTime? updatedAt;

  /// When this tool call reached a terminal status live, or `null` while active
  /// or for replayed history.
  final DateTime? completedAt;

  /// Whether this tool call is actively executing or receiving live updates.
  final bool isStreaming;

  /// Whether the agent allows cancelling this tool call via `tool_call/cancel`
  /// (ACP v2 `capabilities.cancel`).
  final bool canCancel;

  /// Typed, structured presentation payload for rich rendering.
  final AcpToolPresentation? presentation;

  /// Optional live background status label shown on the card while the tool's
  /// detached work continues (e.g. `watching`, `scheduled`, `in background`).
  final String? backgroundStatusLabel;

  /// Elapsed duration when both [startedAt] and [completedAt] are known.
  Duration? get duration => startedAt != null && completedAt != null
      ? completedAt!.difference(startedAt!)
      : null;

  /// File locations touched by the tool call.
  final List<AcpToolLocation> locations;

  /// Diffs produced by the tool call.
  final List<AcpDiff> diffs;

  /// Images produced by the tool call.
  final List<AcpImageContent> images;

  /// Audio clips produced by the tool call.
  final List<AcpAudioClip> audio;

  /// Resources (links or embedded contents) produced by the tool call.
  final List<AcpResourceRef> resources;

  /// Interactive MCP App / MCP UI attachments bound to or returned by this tool
  /// call.
  final List<McpUiAttachment> mcpUiAttachments;

  /// Client-run terminals whose live output this tool call embeds, at most
  /// [kAcpToolMaxTerminals].
  final List<String> terminalIds;

  /// ACP v2 agent-owned display terminals referenced by this tool call, at
  /// most [kAcpToolMaxTerminals].
  final List<AcpDisplayTerminal> displayTerminals;

  /// Further terminals the tool call names beyond [terminalIds] and
  /// [displayTerminals], counted but not rendered.
  final int omittedTerminalCount;

  /// Sessions this tool call operates on, in content order.
  final List<AcpSessionLink> sessionLinks;

  @override
  List<Object?> get props => [
    id,
    title,
    kind,
    status,
    rawInput,
    rawOutput,
    rawOutputIsStructured,
    name,
    subject,
    reason,
    startedAt,
    updatedAt,
    completedAt,
    isStreaming,
    backgroundStatusLabel,
    canCancel,
    presentation,
    locations,
    diffs,
    images,
    audio,
    resources,
    mcpUiAttachments,
    terminalIds,
    displayTerminals,
    omittedTerminalCount,
    sessionLinks,
  ];
}

/// Most terminals one tool call renders. Each is a live view with its own
/// listener, so an agent naming thousands must not be able to stall the UI.
const kAcpToolMaxTerminals = 8;

/// Status of a single plan item.
enum AcpPlanItemStatus {
  /// Not yet started.
  pending,

  /// Currently in progress.
  inProgress,

  /// Completed.
  completed,

  /// Skipped, cancelled, or no longer needed.
  skipped,
}

/// Priority of a single plan item.
enum AcpPlanPriority {
  /// Low priority.
  low,

  /// Medium priority.
  medium,

  /// High priority.
  high,
}

/// A single item within an [AcpPlan].
@immutable
class AcpPlanItem extends Equatable {
  /// Creates a plan item.
  const AcpPlanItem({
    required this.title,
    this.status = AcpPlanItemStatus.pending,
    this.priority,
  });

  /// The item description.
  final String title;

  /// The item status.
  final AcpPlanItemStatus status;

  /// The optional priority.
  final AcpPlanPriority? priority;

  @override
  List<Object?> get props => [title, status, priority];
}

/// A plan / task list with derived progress.
@immutable
class AcpPlan extends Equatable {
  /// Creates a plan from ordered [items].
  ///
  /// [items] is defensively wrapped in an unmodifiable list.
  AcpPlan({
    List<AcpPlanItem> items = const [],
    this.markdown,
    this.path,
    this.uri,
  }) : items = List.unmodifiable(items);

  /// Markdown document supplied in place of checklist items.
  final String? markdown;

  /// Optional remote or local file path containing the plan (never logged).
  final String? path;

  /// Optional URI referencing an external plan file (`plan_update`
  /// `type: "file"`, never logged).
  final String? uri;

  /// The ordered plan items.
  final List<AcpPlanItem> items;

  /// Whether this plan is a file/URI reference rather than checklist items or
  /// inline Markdown content.
  bool get isFileReference =>
      items.isEmpty &&
      (markdown == null || markdown!.trim().isEmpty) &&
      ((uri != null && uri!.trim().isNotEmpty) ||
          (path != null && path!.trim().isNotEmpty));

  /// Whether this plan has structured checklist items.
  bool get hasItems => items.isNotEmpty;

  /// Whether this plan is a standalone Markdown or file/URI document without
  /// checklist items.
  bool get isDocument =>
      items.isEmpty &&
      ((markdown != null && markdown!.trim().isNotEmpty) || isFileReference);

  /// The number of completed items.
  int get completedCount =>
      items.where((i) => i.status == AcpPlanItemStatus.completed).length;

  /// The number of finished items (completed or skipped/cancelled).
  int get finishedCount => items
      .where(
        (i) =>
            i.status == AcpPlanItemStatus.completed ||
            i.status == AcpPlanItemStatus.skipped,
      )
      .length;

  /// Whether this plan has items and every item is completed or skipped.
  bool get isAllFinished => totalCount > 0 && finishedCount >= totalCount;

  /// The total number of items.
  int get totalCount => items.length;

  /// Completion fraction in the range `0.0`–`1.0`.
  double get progress => totalCount == 0 ? 0 : finishedCount / totalCount;

  @override
  List<Object?> get props => [items, markdown, path, uri];
}

/// Token usage / context-window metrics for a session.
@immutable
class AcpUsage extends Equatable {
  /// Creates usage metrics.
  const AcpUsage({
    this.contextWindow,
    this.contextUsedTokens,
    this.costAmount,
    this.currency,
    this.turnTotalTokens,
    this.inputTokens,
    this.outputTokens,
    this.thoughtTokens,
    this.cachedReadTokens,
    this.cachedWriteTokens,
    this.modelLabel,
  });

  /// The model context window size in tokens, if reported.
  final int? contextWindow;

  /// Tokens currently occupying the context window, if reported.
  final int? contextUsedTokens;

  /// Cumulative cost in the currency reported by the agent.
  final num? costAmount;

  /// Currency code or non-monetary cost unit reported by the agent.
  final String? currency;

  /// Total tokens consumed in the latest prompt turn, if reported.
  final int? turnTotalTokens;

  /// Input prompt tokens for the latest turn, if reported.
  final int? inputTokens;

  /// Output completion tokens for the latest turn, if reported.
  final int? outputTokens;

  /// Reasoning/thought tokens for the latest turn, if reported.
  final int? thoughtTokens;

  /// Prompt-cache read tokens for the latest turn, if reported.
  final int? cachedReadTokens;

  /// Prompt-cache write tokens for the latest turn, if reported.
  final int? cachedWriteTokens;

  /// Active model label for the session, if known.
  final String? modelLabel;

  /// Fraction of the context window in use (`0.0`–`1.0`), when derivable.
  double? get contextFraction {
    final window = contextWindow;
    final used = contextUsedTokens;
    if (window == null || window <= 0 || used == null) {
      return null;
    }
    return (used / window).clamp(0.0, 1.0);
  }

  /// Whether context-window metrics are present.
  bool get hasContextData => contextWindow != null || contextUsedTokens != null;

  /// Whether per-turn token breakdown metrics are present.
  bool get hasTurnUsage =>
      turnTotalTokens != null ||
      inputTokens != null ||
      outputTokens != null ||
      thoughtTokens != null ||
      cachedReadTokens != null ||
      cachedWriteTokens != null;

  /// Whether any metric is available to render.
  bool get hasData => hasContextData || costAmount != null || hasTurnUsage;

  @override
  List<Object?> get props => [
    contextWindow,
    contextUsedTokens,
    costAmount,
    currency,
    turnTotalTokens,
    inputTokens,
    outputTokens,
    thoughtTokens,
    cachedReadTokens,
    cachedWriteTokens,
    modelLabel,
  ];
}
