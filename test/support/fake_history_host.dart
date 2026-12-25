import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';

/// A bridge that has a whole conversation and answers for its parts.
///
/// Every turn is a prompt, a tool call and an answer, at three positions.
class FakeHistoryHost {
  /// Creates a conversation of [turns] turns, sent in pages of [pageLength]
  /// positions.
  FakeHistoryHost({int turns = 40, this.pageLength = 15}) {
    for (var turn = 0; turn < turns; turn++) {
      addTurn();
    }
  }

  /// The session the conversation is of.
  static const sessionId = 'session';

  /// The key of a chat of the conversation.
  static final key = AcpSessionKey.of(
    hostId: 1,
    providerId: 'claude',
    bridgeId: 'bridge',
    acpSessionId: sessionId,
  );

  /// Most positions in a page.
  final int pageLength;

  /// Counts the conversations the bridge had.
  int epoch = 1;

  /// Whether the bridge has the conversation from its first message.
  bool complete = true;

  /// Whether requests fail.
  bool fails = false;

  /// Holds back every answer until it completes.
  Completer<void>? gate;

  /// Every request, oldest first.
  final requests = <Map<String, Object?>>[];

  final _updates = <Map<String, Object?>>[];

  /// Where each turn starts.
  final _turnStarts = <int>[];

  /// Where what the bridge still has of the conversation starts.
  int _left = 0;

  /// Drops the first [turns] turns, as a bridge does when they take too much
  /// room.
  void drop({required int turns}) {
    _left = _turnStarts[turns];
    complete = false;
  }

  /// How many turns the conversation has.
  int get turns => _turnStarts.length;

  /// The pages asked for.
  Iterable<Map<String, Object?>> get pageRequests =>
      requests.where((request) => request['op'] == 'page');

  /// The text of the prompt of [turn].
  static String promptOf(int turn) => 'Prompt $turn';

  /// The rows of [turn] as [rowsOf] describes them.
  static List<String> rowsOfTurn(int turn) => [
    promptOf(turn),
    'Tool $turn',
    'Answer $turn',
  ];

  /// Goes on with a turn, and returns its updates.
  List<Map<String, Object?>> addTurn() {
    final turn = turns;
    _turnStarts.add(_updates.length);
    final added = <Map<String, Object?>>[
      {
        'sessionUpdate': 'user_message_chunk',
        'content': {'type': 'text', 'text': promptOf(turn)},
      },
      {
        'sessionUpdate': 'tool_call',
        'toolCallId': 'tool-$turn',
        'title': 'Tool $turn',
        'status': 'completed',
      },
      {
        'sessionUpdate': 'agent_message_chunk',
        'messageId': 'answer-$turn',
        'content': {'type': 'text', 'text': 'Answer $turn'},
      },
    ];
    _updates.addAll(added);
    return added;
  }

  /// Has the last turn start a subagent, whose name and answer are [title]
  /// and [answer].
  void addSubagent({required String title, required String answer}) {
    _updates.add({
      'sessionUpdate': 'subagent_update',
      'sessionId': title,
      'title': title,
      'state': {'state': 'idle'},
    });
    addSubagentAnswer(title: title, answer: answer);
  }

  /// Has the subagent called [title] say [answer], and returns the update.
  List<Map<String, Object?>> addSubagentAnswer({
    required String title,
    required String answer,
  }) {
    final update = {
      _childSession: title,
      'sessionUpdate': 'agent_message_chunk',
      'messageId': '$title-$answer',
      'content': {'type': 'text', 'text': answer},
    };
    _updates.add(update);
    return [update];
  }

  /// Has [update] in place of the one at [position].
  void replaceUpdate(int position, Map<String, Object?> update) =>
      _updates[position] = update;

  /// Names, in an update, the subagent that sent it.
  static const _childSession = '_child';

  /// Removes what follows the first [turns] turns, and returns the updates that
  /// tell a chat.
  List<Map<String, Object?>> rewind({required int turns}) {
    epoch++;
    _updates.length = _turnStarts[turns];
    _turnStarts.length = turns;
    return [
      {
        'sessionUpdate': 'cursor_update',
        'cursorId': 'after-${turns - 1}',
        'anchor': {
          'type': 'agent_message',
          'messageId': 'answer-${turns - 1}',
          'position': 'after',
        },
      },
      {'sessionUpdate': 'session_rewound', 'cursorId': 'after-${turns - 1}'},
    ];
  }

  /// Replaces the conversation with one of [turns] turns.
  void replace({required int turns}) {
    epoch++;
    _updates.clear();
    _turnStarts.clear();
    for (var turn = 0; turn < turns; turn++) {
      addTurn();
    }
  }

  /// Applies [updates] to the timeline of a chat.
  static void apply(
    AcpTimelineBuilder builder,
    Iterable<Map<String, Object?>> updates,
  ) {
    for (final update in updates) {
      builder.apply(
        AcpSessionNotification.fromJson({
          'sessionId': sessionId,
          'update': {...update}..remove(_childSession),
        }).update,
        childSessionId: update[_childSession] as String?,
      );
    }
  }

  /// The live timeline of a chat that got the last [turns] turns.
  AcpTimelineBuilder live({required int turns, int maxEntries = 2000}) {
    final builder = AcpTimelineBuilder(
      limits: AcpTimelineLimits(maxEntries: maxEntries),
    );
    apply(builder, _updates.skip(_turnStarts[this.turns - turns]));
    return builder;
  }

  /// A chat with [timeline].
  static AcpSessionState session(
    AcpTimeline timeline, {
    AcpEarlierMessages earlierMessages = AcpEarlierMessages.onHost,
    AcpConnectionStatus status = AcpConnectionStatus.ready,
  }) => AcpSessionState(
    key: key,
    providerLabel: 'Claude Code',
    cwd: '/repo',
    status: status,
    createdAt: DateTime(2026),
    lastActivityAt: DateTime(2026),
    timeline: timeline,
    earlierMessages: earlierMessages,
  );

  /// Answers [request] as the bridge does.
  Future<String> request(Map<String, Object?> request) async {
    requests.add(request);
    final answer = request['op'] == 'index' ? _index(request) : _page(request);
    // On its way.
    await gate?.future;
    if (fails) throw const SocketException('gone');
    return base64Encode(gzip.encode(utf8.encode(jsonEncode(answer))));
  }

  Map<String, Object?> _index(Map<String, Object?> request) {
    int? found;
    int? start;
    final anchors = request['anchors']! as List<Object?>;
    for (final (index, anchor) in anchors.indexed) {
      final position = _updates.indexWhere(
        (update) => switch (anchor! as Map<String, Object?>) {
          {'entity': 'tool_call', 'id': final id} => update['toolCallId'] == id,
          {'entity': 'agent_message', 'id': final id} =>
            update['messageId'] == id,
          {'prompt': final prompt} => _promptOf(update) == prompt,
          _ => false,
        },
      );
      if (position < 0) continue;
      (found, start) = (index, position);
      break;
    }
    return {
      'epoch': epoch,
      if (complete) 'complete': true,
      'anchor': ?found,
      if (start != null && start > 0) 'anchorStart': start,
      'prompts': [
        for (final (position, update) in _updates.indexed.skip(_left))
          if (_promptOf(update) case final text?)
            {'start': position, 'text': text},
      ],
    };
  }

  static String? _promptOf(Map<String, Object?> update) =>
      update['sessionUpdate'] == 'user_message_chunk'
      ? (update['content']! as Map<String, Object?>)['text']! as String
      : null;

  Map<String, Object?> _page(Map<String, Object?> request) {
    if (request['epoch'] != epoch) return {'epoch': epoch, 'stale': true};
    final int from;
    final int to;
    if (request['before'] case final int before) {
      to = before;
      from = math.max(math.min(_left, to), to - pageLength);
    } else {
      from = math.max(_left, request['from'] as int? ?? 0);
      to = math.min(
        request['until'] as int? ?? _updates.length,
        math.min(_updates.length, from + pageLength),
      );
    }
    return {
      'epoch': epoch,
      if (from > 0) 'from': from,
      if (to > 0) 'to': to,
      if (from <= _left) 'first': true,
      'parents': {
        for (final update in _updates.getRange(from, to))
          if (update[_childSession] case final String child) child: sessionId,
      },
      'frames': [
        for (final update in _updates.getRange(from, to))
          {
            'jsonrpc': '2.0',
            'method': 'session/update',
            'params': {
              'sessionId': update[_childSession] ?? sessionId,
              'update': {...update}..remove(_childSession),
            },
          },
      ],
    };
  }
}
