import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';

/// A plain value describing [timeline], for comparing timelines built by
/// different paths. Content blocks compare by identity, so two builders
/// never produce equal entries.
List<Object?> describeAcpTimeline(AcpTimeline timeline) => [
  [
    timeline.overflowed,
    {
      for (final MapEntry(:key, :value) in timeline.childLabels.entries)
        key: [value.title, value.description],
    },
  ],
  for (final entry in [...timeline.entries, ...timeline.queuedPrompts])
    _describeEntry(entry),
];

Object? _describeEntry(AcpTimelineEntry entry) => switch (entry) {
  AcpMessageEntry() => [
    'message',
    entry.role.name,
    entry.order,
    entry.messageId,
    entry.parentToolCallId,
    entry.queued,
    entry.startedAt,
    [for (final block in entry.content) block.toJson()],
  ],
  AcpToolCallEntry() => [
    'tool',
    entry.toolCallId,
    entry.order,
    entry.title,
    entry.name,
    entry.reason,
    entry.toolKind?.value,
    entry.status?.value,
    entry.parentToolCallId,
    entry.isSubagent,
    entry.rawInput,
    entry.rawOutput,
    entry.meta,
    entry.startedAt,
    entry.updatedAt,
    entry.completedAt,
    entry.streamUpdateCount,
    entry.locations.length,
    [
      for (final content in entry.content)
        if (content is AcpToolContentBlock)
          content.content.toJson()
        else
          content.runtimeType.toString(),
    ],
  ],
  AcpActivityRecord() => [
    'activity',
    entry.order,
    entry.kind,
    entry.id,
    entry.scope,
    entry.fields,
    entry.contentRevision,
    _describeEntry(entry.body),
  ],
  AcpQuestionResponseEntry() => [
    'response',
    entry.order,
    entry.toolCallId,
    entry.parentToolCallId,
    entry.sentAt,
    entry.answers,
  ],
  AcpModelChangeEntry() => [
    'model_change',
    entry.order,
    entry.previousModelLabel,
    entry.modelLabel,
    entry.previousModelId,
    entry.modelId,
    entry.changedAt,
  ],
};
