import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/domain/services/acp_history_pages.dart';

/// A bridge that has a whole conversation and answers for its parts.
///
/// Every turn is a prompt, a tool call and an answer, at three positions.
class FakeHistoryHost {
  /// Creates a conversation of [turns] turns, sent in pages of [pageLength]
  /// positions.
  FakeHistoryHost({
    int turns = 40,
    this.pageLength = 15,
    this.sendsRewinds = true,
    this.hasCursors = false,
  }) {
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

  /// Most updates in a page.
  final int pageLength;

  /// Whether the bridge says what a rewind left, as an older one does not.
  final bool sendsRewinds;

  /// Whether the agent can go back to before each prompt but the first, for
  /// which it names the end of the turn before.
  final bool hasCursors;

  /// Counts the conversations the bridge had.
  int epoch = 1;

  /// Whether the bridge has the conversation from its first message.
  bool complete = true;

  /// Most prompts in an index, the newest.
  int? listedPrompts;

  /// Whether requests fail.
  bool fails = false;

  /// Whether requests for a page fail.
  bool failsPages = false;

  /// Holds back every answer until it completes.
  Completer<void>? gate;

  /// Every request, oldest first.
  final requests = <Map<String, Object?>>[];

  /// The updates by position. A rewind leaves a gap, as no position is used
  /// again.
  final _updates = <Map<String, Object?>?>[];

  /// What began each epoch after the first: up to where positions held, and
  /// for a rewind the cursor and where it took place.
  final _epochs = <({int kept, String? cursorId, int end})>[];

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

  /// The cursor that goes back to before the prompt of [turn].
  static String cursorOf(int turn) => 'after-${turn - 1}';

  static Map<String, Object?> _cursorUpdate(int turn) => {
    'sessionUpdate': 'cursor_update',
    'cursorId': cursorOf(turn),
    'anchor': {
      'type': 'agent_message',
      'messageId': 'answer-${turn - 1}',
      'position': 'after',
    },
    'capabilities': {
      'fork': <String, Object?>{},
      'rewind': <String, Object?>{},
    },
  };

  /// Removes what follows the first [turns] turns, and returns the updates that
  /// tell a chat.
  List<Map<String, Object?>> rewind({required int turns}) {
    final cut = _turnStarts[turns];
    _begin(kept: cut, cursorId: cursorOf(turns));
    _turnStarts.length = turns;
    return [
      _cursorUpdate(turns),
      {'sessionUpdate': 'session_rewound', 'cursorId': cursorOf(turns)},
    ];
  }

  /// Does [rewind], for a chat whose [live] timeline has nothing from before
  /// the place it goes back to. The chat asks for what is left.
  Future<void> rewindLive(AcpTimelineBuilder live, {required int turns}) async {
    rewind(turns: turns);
    final firstOrder = live.awaitRewound();
    final page = await readAcpHistoryPage(
      await request({'op': 'page', 'rewound': cursorOf(turns)}),
      sessionId: sessionId,
      firstOrder: firstOrder,
    );
    requests.removeLast();
    live.takeRewound(page.timeline, children: page.children);
  }

  void _begin({required int kept, String? cursorId}) {
    epoch++;
    _epochs.add((kept: kept, cursorId: cursorId, end: _updates.length));
    _updates.fillRange(kept, _updates.length);
  }

  /// Replaces the conversation with one of [turns] turns.
  void replace({required int turns}) {
    _begin(kept: 0);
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
    apply(builder, _updates.skip(_turnStarts[this.turns - turns]).nonNulls);
    if (hasCursors) {
      apply(builder, [
        for (var turn = this.turns - turns + 1; turn < this.turns; turn++)
          _cursorUpdate(turn),
      ]);
    }
    return builder;
  }

  /// A chat with [timeline].
  static AcpSessionState session(
    AcpTimeline timeline, {
    AcpEarlierMessages earlierMessages = AcpEarlierMessages.onHost,
    AcpConnectionStatus status = AcpConnectionStatus.ready,
    AcpInitializeResult? initialization,
  }) => AcpSessionState(
    key: key,
    providerLabel: 'Claude Code',
    cwd: '/repo',
    status: status,
    createdAt: DateTime(2026),
    lastActivityAt: DateTime(2026),
    timeline: timeline,
    earlierMessages: earlierMessages,
    initialization: initialization,
  );

  /// Answers [request] as the bridge does.
  Future<String> request(Map<String, Object?> request) async {
    requests.add(request);
    final answer = request['op'] == 'index' ? _index(request) : _page(request);
    // On its way.
    await gate?.future;
    if (fails || failsPages && request['op'] == 'page') {
      throw const SocketException('gone');
    }
    return base64Encode(gzip.encode(utf8.encode(jsonEncode(answer))));
  }

  Map<String, Object?> _index(Map<String, Object?> request) {
    int? found;
    int? start;
    final anchors = request['anchors']! as List<Object?>;
    for (final (index, anchor) in anchors.indexed) {
      bool isAnchor(Map<String, Object?>? update) => switch (anchor!
          as Map<String, Object?>) {
        {'entity': 'tool_call', 'id': final id} => update?['toolCallId'] == id,
        {'entity': 'agent_message', 'id': final id} =>
          update?['messageId'] == id,
        {'prompt': final prompt} => _promptOf(update) == prompt,
        _ => false,
      };
      final position = _updates.indexWhere(isAnchor);
      if (position < 0) continue;
      // A prompt that the user sent twice is not in one place.
      if ((anchor! as Map).containsKey('prompt') &&
          _updates.lastIndexWhere(isAnchor) != position) {
        continue;
      }
      (found, start) = (index, position);
      break;
    }
    final prompts = [
      for (final (position, update) in _updates.indexed.skip(_left))
        if (_promptOf(update) case final text?)
          {'start': position, 'text': text},
    ];
    return {
      'epoch': epoch,
      if (complete) 'complete': true,
      if (request['since'] case final int since when sendsRewinds)
        'kept': _epochs
            .skip(since - 1)
            .fold<int>(
              _updates.length,
              (kept, began) => math.min(kept, began.kept),
            ),
      'anchor': ?found,
      if (start != null && start > 0) 'anchorStart': start,
      'prompts': prompts.sublist(
        math.max(0, prompts.length - (listedPrompts ?? prompts.length)),
      ),
    };
  }

  static String? _promptOf(Map<String, Object?>? update) =>
      update?['sessionUpdate'] == 'user_message_chunk'
      ? (update!['content']! as Map<String, Object?>)['text']! as String
      : null;

  Map<String, Object?> _page(Map<String, Object?> request) {
    var before = request['before'] as int?;
    if (request['rewound'] case final String cursorId) {
      final rewinds = _epochs.reversed
          .takeWhile((began) => began.cursorId != null)
          .where((began) => began.cursorId == cursorId);
      if (rewinds.isEmpty) return {'epoch': epoch, 'stale': true};
      before = rewinds.first.end;
    } else if (request['epoch'] != epoch) {
      return {'epoch': epoch, 'stale': true};
    }
    final here = [
      for (final (position, update) in _updates.indexed.skip(_left))
        if (update != null) position,
    ];
    final List<int> positions;
    final int from;
    final int to;
    if (before != null) {
      final earlier = here.where((position) => position < before!).toList();
      positions = earlier.sublist(math.max(0, earlier.length - pageLength));
      from = positions.firstOrNull ?? before;
      to = before;
    } else {
      final start = request['from'] as int? ?? 0;
      final until = request['until'] as int? ?? _updates.length;
      positions = here
          .where((position) => position >= start && position < until)
          .take(pageLength)
          .toList();
      from = positions.firstOrNull ?? start;
      // Where the next one is, however far that is after a gap.
      to = positions.isEmpty
          ? start
          : here.where((position) => position > positions.last).firstOrNull ??
                _updates.length;
    }
    final updates = [for (final position in positions) _updates[position]!];
    return {
      'epoch': epoch,
      if (request['rewound'] != null)
        'children': [
          for (final update in _updates.nonNulls)
            if (update['sessionUpdate'] == 'subagent_update')
              update['sessionId'],
        ],
      if (from > 0) 'from': from,
      if (to > 0) 'to': to,
      if (positions.isEmpty || positions.first == here.firstOrNull)
        'first': true,
      if (complete) 'complete': true,
      'parents': {
        for (final update in updates)
          if (update[_childSession] case final String child) child: sessionId,
      },
      'frames': [
        for (final update in [
          ...updates,
          if (hasCursors)
            for (var turn = 1; turn <= turns; turn++)
              if (updates.any(
                (update) => update['messageId'] == 'answer-${turn - 1}',
              ))
                _cursorUpdate(turn),
        ])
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
