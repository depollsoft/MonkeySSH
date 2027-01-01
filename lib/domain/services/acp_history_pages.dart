import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import '../models/acp_content.dart';
import '../models/acp_handoff.dart';
import '../models/acp_json.dart';
import '../models/acp_timeline.dart';
import 'acp_history_load_worker.dart';

/// Reads what a bridge answers about the earlier part of a conversation.
///
/// The bridge keeps the whole conversation. A chat gets the end of it when it
/// attaches, and asks for the rest while the user scrolls: an index with every
/// prompt, and pages of the conversation from or up to any position. A
/// position is a serial number the bridge gave to what the agent sent. See
/// `acp_transcript_pages.go`.

/// A prompt the bridge lists, with the position of its message.
@immutable
final class AcpHistoryPrompt {
  /// Creates a listed prompt.
  const AcpHistoryPrompt({required this.start, required this.text});

  /// Where in the conversation the prompt starts.
  final int start;

  /// How the prompt begins, on one line.
  final String text;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpHistoryPrompt && start == other.start && text == other.text;

  @override
  int get hashCode => Object.hash(start, text);
}

/// Every prompt of a conversation, and where in it a chat's own copy starts.
@immutable
final class AcpHistoryIndex {
  /// Creates an index.
  const AcpHistoryIndex({
    required this.epoch,
    required this.complete,
    required this.prompts,
    this.anchor,
    this.anchorStart,
    this.kept,
  });

  /// Positions hold until the bridge replaces or rewinds the conversation,
  /// which starts a new epoch.
  final int epoch;

  /// Whether the bridge has the conversation from its first message.
  final bool complete;

  /// The prompts, oldest first.
  final List<AcpHistoryPrompt> prompts;

  /// Which of the anchors that were sent has a place in the conversation.
  final int? anchor;

  /// Where that anchor starts.
  final int? anchorStart;

  /// Up to where positions of the epoch that the request named still hold.
  /// `null` when the bridge does not know.
  final int? kept;
}

/// One page of a conversation.
@immutable
final class AcpHistoryPage {
  /// Creates a page.
  const AcpHistoryPage({
    required this.epoch,
    required this.from,
    required this.to,
    required this.first,
    required this.timeline,
    required this.size,
    this.complete = false,
    this.stale = false,
    this.children = const {},
  });

  /// The epoch its positions belong to.
  final int epoch;

  /// Whether the page was refused, because its positions were of an earlier
  /// epoch.
  final bool stale;

  /// Where the page starts.
  final int from;

  /// Where what follows the page starts.
  final int to;

  /// Whether the bridge has nothing before the page.
  final bool first;

  /// Whether the bridge has the conversation from its first message.
  final bool complete;

  /// The messages and tool calls, numbered below those of any live timeline
  /// and in the order of their positions.
  final AcpTimeline timeline;

  /// About how much memory the page takes, in bytes.
  final int size;

  /// All subagents of the conversation, also those that started before the
  /// page. Only a page with what a rewind left has them.
  final Set<String> children;

  /// Whether there was nothing where the page was asked for.
  bool get isEmpty => from == to;
}

/// Names an entry of a chat's own copy to the bridge, and has the order of the
/// entry.
typedef AcpHistoryAnchor = ({AcpJsonMap wire, int order});

/// Most anchors a bridge looks at.
const _maxAnchors = 64;

/// Entries of [live] whose place in the conversation the bridge may know,
/// oldest first.
///
/// An entry the agent gave an id is found by it. A prompt sent from here has
/// none, and is found by its text if no other prompt has the same.
List<AcpHistoryAnchor> acpHistoryAnchors(AcpTimeline live) {
  final entries = live.entries;
  // A copy at its limit drops its oldest entry with each new one. Start where
  // that does not get to before the answer does.
  final skipped = live.overflowed && entries.length > 200
      ? entries.length ~/ 20
      : 0;
  final agentIds = {
    for (final MapEntry(:key, :value) in live.userMessageAliases.entries)
      value: key,
  };
  final anchors = <AcpHistoryAnchor>[];
  for (final entry in entries.skip(skipped)) {
    if (anchors.length >= _maxAnchors) break;
    switch (entry) {
      case AcpToolCallEntry(parentToolCallId: null, :final toolCallId):
        anchors.add((
          wire: {'entity': 'tool_call', 'id': toolCallId},
          order: entry.order,
        ));
      case AcpMessageEntry(parentToolCallId: null, queued: false):
        final id = entry.isLocalPrompt
            ? agentIds[entry.messageId]
            : entry.messageId;
        if (id != null && id.isNotEmpty) {
          anchors.add((
            wire: {
              'entity': switch (entry.role) {
                AcpMessageRole.user => 'user_message',
                AcpMessageRole.agent => 'agent_message',
                AcpMessageRole.thought => 'agent_thought',
              },
              'id': id,
            },
            order: entry.order,
          ));
        }
        final text = acpHistoryPromptText(entry);
        if (text != null) {
          anchors.add((wire: {'prompt': text}, order: entry.order));
        }
      default:
        break;
    }
  }
  return anchors.take(_maxAnchors).toList();
}

/// The start of what the user said in [entry], or `null` when it is no prompt
/// of theirs in the main conversation.
String? acpHistoryPromptText(AcpTimelineEntry entry) {
  if (entry is! AcpMessageEntry ||
      entry.role != AcpMessageRole.user ||
      entry.queued ||
      entry.parentToolCallId != null) {
    return null;
  }
  for (final block in entry.content) {
    if (block is AcpTextContent && block.text.isNotEmpty) {
      // The bridge shortens and compares it.
      final text = block.text;
      return text.startsWith(kAcpHandoffMessageHeader)
          ? null
          : text.substring(0, text.length.clamp(0, 4096));
    }
  }
  return '';
}

/// A smaller answer is read on the calling isolate.
const _workerBodyLength = 32 * 1024;

/// Most that an answer may hold once unpacked.
const _maxUnpackedBytes = 64 * 1024 * 1024;

/// Reads the answer to an index request.
Future<AcpHistoryIndex> readAcpHistoryIndex(String body) async =>
    body.length < _workerBodyLength
    ? _readIndex(body)
    : await compute(_readIndex, body);

/// Reads the answer to a request for a page of [sessionId].
///
/// The entries of the page are numbered by their positions, below those of any
/// live timeline. With [firstOrder] they are numbered from there on instead.
Future<AcpHistoryPage> readAcpHistoryPage(
  String body, {
  required String sessionId,
  int? firstOrder,
}) async {
  final input = (body: body, sessionId: sessionId, firstOrder: firstOrder);
  return body.length < _workerBodyLength
      ? _readPage(input)
      : await compute(_readPage, input);
}

AcpHistoryIndex _readIndex(String body) {
  final answer = _unpack(body);
  final anchor = _position(answer['anchor']);
  return AcpHistoryIndex(
    epoch: _position(answer['epoch']) ?? 0,
    complete: answer['complete'] == true,
    anchor: anchor,
    // The bridge leaves out a position that is zero.
    anchorStart: anchor == null ? null : _position(answer['anchorStart']) ?? 0,
    kept: _position(answer['kept']),
    prompts: List.unmodifiable([
      if (answer['prompts'] case final List<Object?> prompts)
        for (final prompt in prompts)
          if (prompt case {'start': final int start})
            // MonkeyMux writes to the agent itself when a task it handed off
            // is done. The chat does not show that as a prompt.
            if (prompt['text'] case final String text
                when !text.startsWith(kAcpHandoffMessageHeader))
              AcpHistoryPrompt(
                start: start,
                text: text.startsWith(kAcpHandoffContextHeaderPrefix)
                    ? 'Handed-off chat'
                    : text,
              ),
    ]),
  );
}

/// Reads the answer to a request for a part of a picture.
({String data, bool gone}) readAcpHistoryPicture(String body) =>
    switch (_unpack(body)['picture']) {
      {'data': final String data} => (data: data, gone: false),
      {'gone': true} => (data: '', gone: true),
      _ => throw const FormatException('The bridge sent an invalid picture.'),
    };

/// How far apart the entries of two positions are numbered. One message or
/// tool call makes far fewer entries.
const _ordersPerPosition = 1024;

/// Below the orders of all pages.
const _firstPageOrder = -(1 << 50);

AcpHistoryPage _readPage(
  ({String body, String sessionId, int? firstOrder}) input,
) {
  final answer = _unpack(input.body);
  final from = _position(answer['from']) ?? 0;
  final timeline = AcpTimelineBuilder(
    recordTimestamps: false,
    firstOrder: input.firstOrder ?? _firstPageOrder + from * _ordersPerPosition,
  );
  final frames = [
    if (answer['frames'] case final List<Object?> frames)
      for (final frame in frames)
        if (frame is Map<String, Object?>) frame,
  ];
  final parents = _childParents(answer, frames, input.sessionId);
  for (final frame in frames) {
    final owned = AcpHistoryAbsorber.appliedUpdate(
      frame,
      sessionId: input.sessionId,
      childParents: parents,
    );
    if (owned == null) continue;
    try {
      timeline.apply(
        owned.update,
        createSnapshot: false,
        childSessionId: owned.child,
        recordTimestamps: false,
      );
    } on Object {
      // One that cannot be shown leaves the rest of the page.
      continue;
    }
  }
  final snapshot = timeline.snapshot();
  return AcpHistoryPage(
    epoch: _position(answer['epoch']) ?? 0,
    stale: answer['stale'] == true,
    from: from,
    to: _position(answer['to']) ?? from,
    first: answer['first'] == true,
    complete: answer['complete'] == true,
    timeline: snapshot,
    size: approximateTimelineBytes(snapshot),
    children: {
      if (answer['children'] case final List<Object?> children)
        for (final child in children)
          if (child is String && child.isNotEmpty) child,
    },
  );
}

/// The subagents that [frames] are of, each with the session it works for:
/// those the bridge names, which can have started on an earlier page, and those
/// [frames] announce.
Map<String, String> _childParents(
  Map<String, Object?> answer,
  List<Map<String, Object?>> frames,
  String sessionId,
) {
  final parents = <String, String>{
    if (answer['parents'] case final Map<String, Object?> named)
      for (final MapEntry(key: child, value: parent) in named.entries)
        if (parent is String &&
            parent.isNotEmpty &&
            child.isNotEmpty &&
            child != parent &&
            child != sessionId)
          child: parent,
  };
  for (final frame in frames) {
    final params = AcpJson.object(frame['params']);
    final update = AcpJson.object(params?['update']);
    if (params == null ||
        update == null ||
        update['sessionUpdate'] != 'subagent_update') {
      continue;
    }
    final parent = AcpJson.identifier(params, 'sessionId');
    final child = AcpJson.identifier(update, 'sessionId');
    if (parent == null ||
        child == null ||
        child.isEmpty ||
        child == parent ||
        child == sessionId) {
      continue;
    }
    parents.putIfAbsent(child, () => parent);
  }
  return parents;
}

int? _position(Object? value) => value is int && value >= 0 ? value : null;

Map<String, Object?> _unpack(String body) {
  final bytes = BytesBuilder(copy: false);
  gzip.decoder.startChunkedConversion(_BoundedSink(bytes))
    ..add(base64Decode(body))
    ..close();
  final answer = jsonDecode(utf8.decode(bytes.takeBytes()));
  if (answer is! Map<String, Object?>) {
    throw const FormatException('The bridge sent an invalid history answer.');
  }
  return answer;
}

/// Collects what is unpacked, and gives up once that is too much.
final class _BoundedSink implements Sink<List<int>> {
  _BoundedSink(this._bytes);

  final BytesBuilder _bytes;

  @override
  void add(List<int> data) {
    if (_bytes.length + data.length > _maxUnpackedBytes) {
      throw const FormatException('The history answer is too large.');
    }
    _bytes.add(data);
  }

  @override
  void close() {}
}
