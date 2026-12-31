part of 'acp_timeline.dart';

/// Version of the JSON that [AcpTimelineRecord.toJson] writes. A record of
/// another version is not read.
const kAcpTimelineRecordVersion = 1;

/// Everything a settled [AcpTimelineBuilder] holds, to save outside the app's
/// memory and build on after a restart.
///
/// Its parts are immutable, so taking one costs little and [toJson] can run
/// on a worker isolate while the builder goes on.
@immutable
final class AcpTimelineRecord {
  const AcpTimelineRecord._({
    required this.entries,
    required this.nextOrder,
    required this.nextLocalUserMessageId,
    required this.nextActivityUpdateSequence,
    required this.legacyPlanUpdateSequence,
    required this.reconciledThroughOrder,
    required this.turnStartOrder,
    required this.lastChunkOrder,
    required this.overflowed,
    required this.openMessages,
    required this.openTailMeta,
    required this.openTailExtensions,
    required this.userMessageAliases,
    required this.cursors,
    required this.childLabels,
    required this.childRuntimes,
    required this.evictedChildren,
    required this.terminals,
  });

  /// The conversation, in delivery order.
  final List<AcpTimelineEntry> entries;

  /// Order the next entry gets.
  final int nextOrder;

  /// Number the next prompt sent from here gets in its local id.
  final int nextLocalUserMessageId;

  /// Sequence of the last activity update.
  final int nextActivityUpdateSequence;

  /// See [AcpTimeline.legacyPlanUpdateSequence].
  final int legacyPlanUpdateSequence;

  /// Last order an echo was matched to.
  final int reconciledThroughOrder;

  /// Order at which the last turn started.
  final int turnStartOrder;

  /// Order of the entry the last chunk went to.
  final int? lastChunkOrder;

  /// See [AcpTimeline.overflowed].
  final bool overflowed;

  /// The message each session still writes to, by child session.
  final Map<String?, ({int index, int order, bool plain})> openMessages;

  /// `_meta` of the last chunk of the root's open message.
  final AcpJsonMap? openTailMeta;

  /// Extension fields of the last chunk of the root's open message.
  final AcpJsonMap? openTailExtensions;

  /// The id the agent gave each prompt sent from here, with its local id.
  final Map<String, String> userMessageAliases;

  /// The root session's cursors.
  final AcpSessionCursors cursors;

  /// See [AcpTimeline.childLabels].
  final Map<String, AcpChildLabel> childLabels;

  /// See [AcpTimeline.childRuntimes].
  final Map<String, AcpChildRuntime> childRuntimes;

  /// Children whose launch record was trimmed.
  final List<String> evictedChildren;

  /// See [AcpTimeline.terminals].
  final Map<String, AcpDisplayTerminal> terminals;

  /// Encodes this record.
  AcpJsonMap toJson() => <String, Object?>{
    'version': kAcpTimelineRecordVersion,
    'entries': [for (final entry in entries) _entryToJson(entry)],
    'nextOrder': nextOrder,
    'nextLocalId': nextLocalUserMessageId,
    'activitySequence': nextActivityUpdateSequence,
    'planSequence': legacyPlanUpdateSequence,
    'reconciledThrough': reconciledThroughOrder,
    'turnStart': turnStartOrder,
    'lastChunkOrder': ?lastChunkOrder,
    if (overflowed) 'overflowed': true,
    if (openMessages.isNotEmpty)
      'open': [
        for (final MapEntry(:key, :value) in openMessages.entries)
          [key, value.index, value.order, value.plain],
      ],
    'openMeta': ?openTailMeta,
    'openExtensions': ?openTailExtensions,
    if (userMessageAliases.isNotEmpty) 'aliases': userMessageAliases,
    if (!cursors.isEmpty)
      'cursors': [
        for (final cursor in cursors.values)
          {
            'id': cursor.cursorId,
            if (cursor.anchor case final anchor?)
              'anchor': [anchor.type, anchor.entityId, anchor.position],
            if (cursor.canFork) 'fork': true,
            if (cursor.canRewind) 'rewind': true,
            if (!cursor.hasCapabilities) 'unsaid': true,
          },
      ],
    if (childLabels.isNotEmpty)
      'childLabels': {
        for (final MapEntry(:key, :value) in childLabels.entries)
          key: [value.title, value.description],
      },
    if (childRuntimes.isNotEmpty)
      'childRuntimes': {
        for (final MapEntry(:key, :value) in childRuntimes.entries)
          key: [
            value.agent,
            value.providerId,
            value.model,
            value.defaultModel,
            value.parentSessionId,
          ],
      },
    if (evictedChildren.isNotEmpty) 'evictedChildren': evictedChildren,
    if (terminals.isNotEmpty)
      'terminals': {
        for (final MapEntry(:key, :value) in terminals.entries)
          key: {
            'id': value.terminalId,
            'command': ?value.command,
            'cwd': ?value.cwd,
            if (value.size case final size?) 'size': [size.cols, size.rows],
            if (value.output.isNotEmpty) 'output': value.output,
            if (value.hasWholeOutput) 'whole': true,
            if (value.outputTruncated) 'truncated': true,
            if (value.strayBytes.isNotEmpty) 'stray': value.strayBytes,
            if (value.pendingBytes.isNotEmpty) 'pending': value.pendingBytes,
            if (value.exitStatus case final exit?)
              'exit': _extended(exit, {
                'exitCode': ?exit.exitCode,
                'signal': ?exit.signal,
              }),
            if (value.hasCapabilities) 'canCancel': value.canCancel,
          },
      },
  };
}

/// Saving a builder and building on what was saved.
extension AcpTimelineRecording on AcpTimelineBuilder {
  /// What this builder holds, or `null` when a restart could not restore it:
  /// a prompt still waits to be sent, or an entry shows an MCP app, which
  /// lives only as long as its connection.
  ///
  /// Take it between turns. What the builder remembers to match the echo of a
  /// running prompt is not in it.
  AcpTimelineRecord? record() {
    if (_queuedPrompts.isNotEmpty ||
        _entries.any(
          (entry) =>
              entry is AcpToolCallEntry && entry.mcpUiAttachments.isNotEmpty,
        )) {
      return null;
    }
    return AcpTimelineRecord._(
      entries: List<AcpTimelineEntry>.unmodifiable(_entries),
      nextOrder: _nextOrder,
      nextLocalUserMessageId: _nextLocalUserMessageId,
      nextActivityUpdateSequence: _nextActivityUpdateSequence,
      legacyPlanUpdateSequence: _legacyPlanUpdateSequence,
      reconciledThroughOrder: _reconciledThroughOrder,
      turnStartOrder: _turnStartOrder,
      lastChunkOrder: _lastChunkOrder,
      overflowed: _overflowed,
      openMessages: Map.unmodifiable({
        for (final MapEntry(:key, value: (:position, :order, :plain))
            in _openMessages.entries)
          key: (index: position - _dropped, order: order, plain: plain),
      }),
      openTailMeta: _openTailMeta,
      openTailExtensions: _openTailExtensions,
      userMessageAliases: Map.unmodifiable(_userMessageAliases()),
      cursors: _cursors.snapshot(),
      childLabels: Map.unmodifiable(_childLabels),
      childRuntimes: Map.unmodifiable(_childRuntimes),
      evictedChildren: List.unmodifiable(_evictedChildren),
      terminals: Map.unmodifiable({
        for (final MapEntry(:key, :value) in _terminals.entries)
          key: value.snapshot(),
      }),
    );
  }
}

/// Builds on what [AcpTimelineRecord.toJson] encoded.
///
/// Throws a [FormatException] for anything else, including a record of
/// another version.
AcpTimelineBuilder acpTimelineBuilderFromRecord(
  AcpJsonMap json, {
  DateTime Function()? clock,
  AcpTimelineLimits limits = const AcpTimelineLimits(),
}) {
  try {
    if (json['version'] != kAcpTimelineRecordVersion) {
      throw const FormatException('Unknown timeline record version');
    }
    final builder = AcpTimelineBuilder(clock: clock, limits: limits)
      .._nextOrder = json['nextOrder']! as int
      .._nextLocalUserMessageId = json['nextLocalId']! as int
      .._nextActivityUpdateSequence = json['activitySequence']! as int
      .._legacyPlanUpdateSequence = json['planSequence']! as int
      .._reconciledThroughOrder = json['reconciledThrough']! as int
      .._turnStartOrder = json['turnStart']! as int
      .._lastChunkOrder = json['lastChunkOrder'] as int?
      .._overflowed = json['overflowed'] == true
      .._openTailMeta = json['openMeta'] as AcpJsonMap?
      .._openTailExtensions = json['openExtensions'] as AcpJsonMap?;
    for (final item in json['entries']! as List<Object?>) {
      final entry = _entryFromJson(item! as AcpJsonMap);
      builder._entries.add(entry);
      builder._totalBytes += approximateTimelineEntryBytes(entry);
      if (entry is AcpQuestionResponseEntry) {
        builder._lastResponseOrder = entry.order;
      }
    }
    for (final item in json['open'] as List? ?? const <Object?>[]) {
      final [scope as String?, index as int, order as int, plain as bool] =
          item! as List;
      builder._openMessages[scope] = (
        position: index,
        order: order,
        plain: plain,
      );
    }
    // Drops an open message whose entry is not there.
    builder._rebuildIndexes();
    (json['aliases'] as AcpJsonMap? ?? const {}).forEach((remote, local) {
      builder._authoritativeRemoteIdsByLocal[local! as String] = remote;
      builder._echoedRemoteUserMessages[remote] = _EchoedRemoteUserMessage(
        localMessageId: local as String,
        authoritative: true,
      );
    });
    for (final item in json['cursors'] as List? ?? const <Object?>[]) {
      final cursor = item! as AcpJsonMap;
      final anchor = cursor['anchor'] as List?;
      builder._cursors.apply(
        AcpCursorUpdate(
          cursorId: cursor['id']! as String,
          anchor: anchor == null
              ? null
              : AcpCursorAnchor(
                  type: anchor[0] as String,
                  entityId: anchor[1] as String,
                  position: anchor[2] as String,
                ),
          hasCapabilities: cursor['unsaid'] != true,
          canFork: cursor['fork'] == true,
          canRewind: cursor['rewind'] == true,
        ),
      );
    }
    (json['childLabels'] as AcpJsonMap? ?? const {}).forEach((child, value) {
      final [title as String?, description as String?] = value! as List;
      builder._childLabels[child] = (title: title, description: description);
    });
    (json['childRuntimes'] as AcpJsonMap? ?? const {}).forEach((child, value) {
      final fields = (value! as List).cast<String?>();
      builder._childRuntimes[child] = AcpChildRuntime(
        agent: fields[0],
        providerId: fields[1],
        model: fields[2],
        defaultModel: fields[3],
        parentSessionId: fields[4],
      );
    });
    builder._evictedChildren.addAll(
      (json['evictedChildren'] as List? ?? const <Object?>[]).cast<String>(),
    );
    (json['terminals'] as AcpJsonMap? ?? const {}).forEach((key, value) {
      final fields = value! as AcpJsonMap;
      final size = fields['size'] as List?;
      final exit = fields['exit'] as AcpJsonMap?;
      builder._terminals[key] = _MutableDisplayTerminal(fields['id']! as String)
        ..command = fields['command'] as String?
        ..cwd = fields['cwd'] as String?
        ..size = size == null
            ? null
            : AcpTerminalSize(cols: size[0] as int, rows: size[1] as int)
        ..exitStatus = exit == null
            ? null
            : AcpDisplayTerminalExitStatus.fromJson(exit)
        ..hasWholeOutput = fields['whole'] == true
        ..canCancel = fields['canCancel'] == true
        ..hasCapabilities = fields['canCancel'] != null
        ..decoder.restore(
          fields['output'] as String? ?? '',
          truncated: fields['truncated'] == true,
          strayBytes: (fields['stray'] as List? ?? const <Object?>[])
              .cast<int>(),
          pendingBytes: (fields['pending'] as List? ?? const <Object?>[])
              .cast<int>(),
        );
    });
    return builder;
    // A damaged record must read as one, whatever is wrong with it.
    // ignore: avoid_catching_errors
  } on Error {
    throw const FormatException('Damaged timeline record');
  }
}

/// [fields] with what the wire carried besides them.
AcpJsonMap _extended(AcpExtensible value, AcpJsonMap fields) =>
    <String, Object?>{
      ...fields,
      if (value.meta.isNotEmpty) '_meta': value.meta,
      ...value.extensions,
    };

int? _timeToJson(DateTime? time) => time?.microsecondsSinceEpoch;

DateTime? _timeFromJson(Object? value) =>
    value == null ? null : DateTime.fromMicrosecondsSinceEpoch(value as int);

AcpJsonMap _entryToJson(AcpTimelineEntry entry) => switch (entry) {
  AcpMessageEntry() => _messageToJson(entry),
  AcpToolCallEntry() => <String, Object?>{
    'kind': 'tool',
    'order': entry.order,
    'id': entry.toolCallId,
    'title': ?entry.title,
    'name': ?entry.name,
    'reason': ?entry.reason,
    'toolKind': ?entry.toolKind?.value,
    'status': ?entry.status?.value,
    if (entry.content.isNotEmpty)
      'content': [for (final item in entry.content) _toolContentToJson(item)],
    if (entry.hasWholeContent) 'whole': true,
    if (entry.contentTruncated) 'contentTruncated': true,
    if (entry.hasUnlistedDiffs) 'hasUnlistedDiffs': true,
    'images': [
      entry._imageState.embedded,
      entry._imageState.links,
      entry._imageState.restricted,
    ],
    if (entry.locations.isNotEmpty)
      'locations': [
        for (final location in entry.locations)
          _extended(location, {'path': location.path, 'line': ?location.line}),
      ],
    'rawInput': ?entry.rawInput,
    'rawOutput': ?entry.rawOutput,
    if (entry.hasCapabilities) 'canCancel': entry.canCancel,
    'parent': ?entry.parentToolCallId,
    if (entry.isSubagent) 'subagent': true,
    if (entry.meta.isNotEmpty) 'meta': entry.meta,
    'startedAt': ?_timeToJson(entry.startedAt),
    'updatedAt': ?_timeToJson(entry.updatedAt),
    'completedAt': ?_timeToJson(entry.completedAt),
    'updates': entry.streamUpdateCount,
    'output': ?entry.streamedTerminalOutput,
    if (entry.streamedTerminalOutputTruncated) 'outputTruncated': true,
    'terminalId': ?entry.streamedTerminalId,
    'terminalCwd': ?entry.streamedTerminalCwd,
    'exitCode': ?entry.streamedTerminalExitCode,
    'signal': ?entry.streamedTerminalSignal,
  },
  AcpActivityRecord() => <String, Object?>{
    'kind': 'activity',
    'order': entry.order,
    'family': entry.kind,
    'id': entry.id,
    'scope': ?entry.scope,
    'fields': entry.fields,
    'revision': entry.contentRevision,
    'sequence': entry.updateSequence,
    'body': _messageToJson(entry.body),
  },
  AcpQuestionResponseEntry() => <String, Object?>{
    'kind': 'answers',
    'order': entry.order,
    'sentAt': _timeToJson(entry.sentAt),
    'toolCallId': ?entry.toolCallId,
    'parent': ?entry.parentToolCallId,
    'answers': [
      for (final answer in entry.answers)
        [answer.question, answer.answer, answer.note],
    ],
  },
  AcpModelChangeEntry() => <String, Object?>{
    'kind': 'model',
    'order': entry.order,
    'from': entry.previousModelLabel,
    'to': entry.modelLabel,
    'fromId': ?entry.previousModelId,
    'toId': ?entry.modelId,
    'at': ?_timeToJson(entry.changedAt),
  },
};

AcpTimelineEntry _entryFromJson(AcpJsonMap json) {
  final order = json['order']! as int;
  switch (json['kind']) {
    case 'message':
      return _messageFromJson(json);
    case 'tool':
      final [embedded as int, links as int, restricted as bool] =
          json['images']! as List;
      return AcpToolCallEntry._(
        toolCallId: json['id']! as String,
        order: order,
        title: json['title'] as String?,
        name: json['name'] as String?,
        reason: json['reason'] as String?,
        toolKind: switch (json['toolKind']) {
          final String kind => AcpToolKind(kind),
          _ => null,
        },
        status: switch (json['status']) {
          final String status => AcpToolStatus(status),
          _ => null,
        },
        content: AcpJson.objectList(json['content'], AcpToolContent.fromJson),
        hasWholeContent: json['whole'] == true,
        contentTruncated: json['contentTruncated'] == true,
        hasUnlistedDiffs: json['hasUnlistedDiffs'] == true,
        imageState: (embedded: embedded, links: links, restricted: restricted),
        locations: AcpJson.objectList(
          json['locations'],
          AcpToolLocation.fromJson,
        ),
        rawInput: json['rawInput'],
        rawOutput: json['rawOutput'],
        canCancel: json['canCancel'] == true,
        hasCapabilities: json['canCancel'] != null,
        parentToolCallId: json['parent'] as String?,
        isSubagent: json['subagent'] == true,
        meta: json['meta'] as AcpJsonMap? ?? const <String, Object?>{},
        startedAt: _timeFromJson(json['startedAt']),
        updatedAt: _timeFromJson(json['updatedAt']),
        completedAt: _timeFromJson(json['completedAt']),
        streamUpdateCount: json['updates']! as int,
        streamedTerminalOutput: json['output'] as String?,
        streamedTerminalOutputTruncated: json['outputTruncated'] == true,
        streamedTerminalId: json['terminalId'] as String?,
        streamedTerminalCwd: json['terminalCwd'] as String?,
        streamedTerminalExitCode: json['exitCode'] as int?,
        streamedTerminalSignal: json['signal'] as String?,
      );
    case 'activity':
      return AcpActivityRecord(
        order: order,
        kind: json['family']! as String,
        id: json['id']! as String,
        scope: json['scope'] as String?,
        fields: AcpJson.immutableObject(json['fields']! as AcpJsonMap),
        contentRevision: json['revision']! as int,
        updateSequence: json['sequence']! as int,
        body: _messageFromJson(json['body']! as AcpJsonMap),
      );
    case 'answers':
      return AcpQuestionResponseEntry(
        order: order,
        sentAt: _timeFromJson(json['sentAt'])!,
        toolCallId: json['toolCallId'] as String?,
        parentToolCallId: json['parent'] as String?,
        answers: [
          for (final item in json['answers']! as List)
            (
              question: (item as List)[0] as String,
              answer: item[1] as String?,
              note: item[2] as String?,
            ),
        ],
      );
    case 'model':
      return AcpModelChangeEntry(
        order: order,
        previousModelLabel: json['from']! as String,
        modelLabel: json['to']! as String,
        previousModelId: json['fromId'] as String?,
        modelId: json['toId'] as String?,
        changedAt: _timeFromJson(json['at']),
      );
  }
  throw const FormatException('Unknown timeline entry');
}

AcpJsonMap _messageToJson(AcpMessageEntry entry) => <String, Object?>{
  'kind': 'message',
  'role': entry.role.name,
  'order': entry.order,
  'id': ?entry.messageId,
  'parent': ?entry.parentToolCallId,
  if (entry.isWhole) 'whole': true,
  if (entry.droppedSize != 0) 'dropped': entry.droppedSize,
  'at': ?_timeToJson(entry.startedAt),
  'content': [for (final block in entry.content) block.toJson()],
};

AcpMessageEntry _messageFromJson(AcpJsonMap json) => AcpMessageEntry(
  role: AcpMessageRole.values.byName(json['role']! as String),
  order: json['order']! as int,
  messageId: json['id'] as String?,
  parentToolCallId: json['parent'] as String?,
  isWhole: json['whole'] == true,
  droppedSize: json['dropped'] as int? ?? 0,
  startedAt: _timeFromJson(json['at']),
  content: AcpJson.objectList(json['content'], AcpContentBlock.fromJson),
);

AcpJsonMap _toolContentToJson(AcpToolContent item) => switch (item) {
  AcpToolContentBlock() => _extended(item, {
    'type': item.type,
    'content': item.content.toJson(),
  }),
  AcpToolDiff() => _extended(item, {
    'type': item.type,
    'path': item.path,
    'oldText': ?item.oldText,
    'newText': item.newText,
    if (item.changes.isNotEmpty)
      'changes': [
        for (final change in item.changes)
          _extended(change, {
            'operation': change.operation,
            'path': change.path,
            'oldPath': ?change.oldPath,
            'fileType': ?change.fileType,
            'mimeType': ?change.mimeType,
          }),
      ],
    if (item.patch case final patch?)
      'patch': _extended(patch, {'format': patch.format, 'text': patch.text}),
  }),
  AcpToolTerminal() => _extended(item, {
    'type': item.type,
    'terminalId': item.terminalId,
  }),
  AcpToolSessionReference() => _extended(item, {
    'type': item.type,
    'sessionId': item.sessionId,
  }),
  AcpUnknownToolContent() => item.raw,
};
