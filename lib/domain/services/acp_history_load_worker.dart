import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import '../models/acp_json.dart';
import '../models/acp_timeline.dart';
import '../models/acp_updates.dart';
import '../models/mcp_ui.dart';
import '../models/monkeymux_acp_bridge.dart';
import 'acp_card_deltas.dart';

/// A run of bridge output sequences whose updates the worker applied, both
/// ends included. The transport still commits and acknowledges each one.
typedef AcpAbsorbedSequences = ({int first, int last});

/// A child session the history announces that the absorber does not know.
/// Whether the loading session takes the child is the controller's decision:
/// the absorber reads nothing more until it is answered.
final class AcpChildSessionQuery {
  /// Creates a query.
  const AcpChildSessionQuery({
    required this.id,
    required this.parent,
    required this.child,
    this.requireApproval = false,
    this.permissionPolicy,
  });

  /// Identifies the query in its answer.
  final int id;

  /// Session whose update announced [child].
  final String parent;

  /// The announced session.
  final String child;

  /// Whether the announcement explicitly restricted [child]'s permissions
  /// (`_meta.monkeyssh.permissionPolicy` is `'ask'` or `'readOnly'`).
  final bool requireApproval;

  /// Explicit restricted policy from `_meta.monkeyssh.permissionPolicy`
  /// (`'ask'` or `'readOnly'`), if present.
  final String? permissionPolicy;
}

/// Bridge input a worker was given: one undecoded MonkeyMux control line, or
/// wire bytes the transport had already decoded.
typedef AcpHistoryLoadInput = ({
  bool controlLine,
  int generation,
  Uint8List bytes,
});

/// Builds a loading session's transcript from bridge wire frames.
///
/// A `session/load` replays the whole conversation as `session/update`
/// notifications. Decoding them and applying them to a timeline is most of
/// what a load costs, and none of it needs the UI isolate: nothing reads the
/// timeline until the load ends. This takes the wire text, applies the
/// loading session's transcript updates to [timeline] itself, and hands
/// everything else back as frames for the transport to process as usual.
/// Like the transport, it reads output frames only on a channel that has
/// completed its handshake: pass `connected` when it starts on one that has.
///
/// It applies only what the session controller would apply to its loading
/// timeline and to nothing else: messages and their content chunks, tool
/// calls with their content and display terminals, activity and cursors of
/// the loading session, and of its child sessions. Updates that
/// change session state (plan, usage, modes, commands, title) pass through
/// untouched; the timeline ignores those. It stops, leaving the rest of its
/// input unread, at the load's response and at anything the controller
/// writes to the timeline itself: a replayed pending frame, a permission
/// request or an MCP UI tool event.
///
/// A child session belongs to the load once the controller has taken it. At
/// the first update that announces one, the absorber emits an
/// [AcpChildSessionQuery] and waits for [resolveChild].
final class AcpHistoryAbsorber {
  /// Creates an absorber for the load of [sessionId] that [loadRequestId]
  /// started on [bridgeId].
  AcpHistoryAbsorber({
    required this.bridgeId,
    required this.sessionId,
    required this.loadRequestId,
    Map<String, String> childParents = const {},
    Map<String, AcpToolCallEntry> toolCallDefaults = const {},
    this.maxFrameBytes = monkeyMuxAcpBridgeMaxFrameBytes,
    bool connected = false,
    int handshakeHighWater = 0,
    this.cards,
  }) : _children = Map.of(childParents),
       _helloSeen = connected,
       _handshakeHighWater = handshakeHighWater,
       timeline = AcpTimelineBuilder(
         toolCallDefaults: toolCallDefaults,
         recordTimestamps: false,
       );

  /// Bridge whose output frames are read.
  final String bridgeId;

  /// Session being loaded.
  final String sessionId;

  /// JSON-RPC id of the `session/load` request. Its response ends the load.
  final Object loadRequestId;

  /// Largest frame the transport and the JSON-RPC connection accept.
  final int maxFrameBytes;

  /// The transcript built so far.
  final AcpTimelineBuilder timeline;

  /// The tool cards that the bridge may send changes to, as of the frames read,
  /// or `null` when it was not asked for changes.
  AcpCardLines? cards;

  /// Child sessions the controller owns, each with the session that
  /// announced it.
  final Map<String, String> _children;
  final Map<String, String> _restrictedChildren = <String, String>{};
  AcpChildSessionQuery? _query;
  var _queries = 0;
  ({String child, String parent, bool adopt})? _answer;
  final _partial = <String>[];
  var _partialLength = 0;
  bool _helloSeen;

  /// The channel's sequence high water at its handshake. Output up to it is
  /// the bridge's replay.
  int _handshakeHighWater;
  var _highWater = 0;
  int? _runFirst;
  var _runLast = 0;

  /// Why the absorber stopped reading, or `null` while it reads.
  String? stopReason;

  /// Updates applied to [timeline].
  int absorbedCount = 0;

  /// The query the absorber waits on, if any. Until [resolveChild] answers
  /// it, [addWireText] only keeps what it is given.
  AcpChildSessionQuery? get childQuery => _query;

  /// Answers the query [id]: whether the controller took the child. Reads
  /// on from the update that announced it, appending to [out] as
  /// [addWireText] does. An answer to any other query is ignored.
  void resolveChild(int id, List<Object> out, {required bool adopt}) {
    // A refusal leaves the announcement to be dropped, as the controller
    // drops it.
    final query = _query;
    if (query == null || query.id != id || stopReason != null) return;
    _query = null;
    _answer = (child: query.child, parent: query.parent, adopt: adopt);
    addWireText(takeCarry(), out);
    _answer = null;
  }

  /// Forgets the partial frame, handshake and open query of a channel that
  /// was replaced. The bridge sends that output again.
  void reset() {
    if (stopReason != null) return;
    if (cards != null) cards = AcpCardLines();
    _partial.clear();
    _partialLength = 0;
    _helloSeen = false;
    _handshakeHighWater = 0;
    _query = null;
    _answer = null;
  }

  /// Wire text not read: a partial frame, or after a stop everything from
  /// the frame that caused it.
  String takeCarry() {
    final carry = _partial.join();
    _partial.clear();
    _partialLength = 0;
    return carry;
  }

  /// Reads [text], the next wire output of the bridge channel. Appends to
  /// [out], in order, an [AcpAbsorbedSequences] for each run of applied
  /// updates and a [Uint8List] for each frame left to the transport.
  void addWireText(String text, List<Object> out) {
    var start = 0;
    while (stopReason == null && _query == null) {
      final newline = text.indexOf('\n', start);
      if (newline < 0) break;
      var frame = text.substring(start, newline);
      if (_partial.isNotEmpty) {
        _partial.add(frame);
        frame = _partial.join();
        _partial.clear();
        _partialLength = 0;
      }
      if (cards case final cards?) {
        if (cards.restoreText(frame) case final restored?) {
          frame = restored;
        } else {
          // The transport cannot restore it either, and attaches again.
          stopReason = 'card_delta_refused';
        }
      }
      if (stopReason == null && _readFrame(frame, out)) {
        start = newline + 1;
      } else {
        // Leave the frame that stopped the load for the transport, or the
        // one that waits on a query to be read again.
        _keep(frame);
        _keep('\n');
        start = newline + 1;
        break;
      }
    }
    if (start < text.length) {
      _keep(start == 0 ? text : text.substring(start));
    }
    if (stopReason == null &&
        _query == null &&
        _partialLength > maxFrameBytes) {
      // Longer in UTF-16 units than the frame limit in bytes: the transport
      // reports the oversized frame.
      stopReason = 'frame_too_large';
    }
    _endRun(out);
  }

  void _keep(String text) {
    _partial.add(text);
    _partialLength += text.length;
  }

  void _pass(String frame, List<Object> out) {
    _endRun(out);
    out.add(utf8.encode(frame));
  }

  void _endRun(List<Object> out) {
    final first = _runFirst;
    if (first == null) return;
    out.add((first: first, last: _runLast));
    _runFirst = null;
  }

  /// Reads one frame. Returns false when the load stops before it, or waits
  /// on a query about it.
  bool _readFrame(String line, List<Object> out) {
    final frame = line.endsWith('\r')
        ? line.substring(0, line.length - 1)
        : line;
    if (frame.isEmpty) return true;
    final message = _decodeObject(frame);
    if (message == null ||
        message['version'] != monkeyMuxAcpBridgeProtocolVersion) {
      _pass(frame, out);
      return true;
    }
    final type = message['type'];
    final data = message['data'];
    if (type == 'hello') {
      _helloSeen = true;
      final bridge = message['bridge'];
      final next = bridge is Map ? bridge['nextSequence'] : null;
      _handshakeHighWater = next is int && next > 0 ? next : 0;
    }
    if (type == 'pending' &&
        data is Map &&
        (data['method'] == 'session/update' ||
            data['method'] == 'session/request_permission' ||
            data['method'] == kMcpUiToolEventMethod)) {
      // Replayed transcript frames, and the tool call of a replayed
      // permission request, go to whichever timeline is loading.
      stopReason = 'pending_replay';
      return false;
    }
    if (type != 'output' ||
        !_helloSeen ||
        message['bridgeId'] != bridgeId ||
        data is! Map ||
        data['jsonrpc'] != '2.0') {
      _pass(frame, out);
      return true;
    }
    final rawSequence = message['sequence'];
    final sequence = rawSequence == null
        ? 0
        : (rawSequence is int && rawSequence >= 0 ? rawSequence : null);
    if (sequence == null) {
      _pass(frame, out);
      return true;
    }
    if (!data.containsKey('method')) {
      _pass(frame, out);
      if (data['id'] == loadRequestId) stopReason = 'loaded';
      return true;
    }
    final method = data['method'];
    if (method == 'session/request_permission' ||
        method == kMcpUiToolEventMethod) {
      // The controller puts a permission's tool call and an MCP UI event
      // into the loading timeline, at this point of the replay.
      stopReason = 'timeline_event';
      return false;
    }
    // An `id` of null makes a notification, as the connection reads it.
    if (method != 'session/update' || data['id'] != null) {
      _pass(frame, out);
      return true;
    }
    final owned = _fitsFrameLimit(frame)
        ? _ownedUpdate(data, sessionId: sessionId, childParents: _children)
        : null;
    if (owned == null) {
      _pass(frame, out);
      return true;
    }
    final (:update, :session) = owned;
    final scope = session == sessionId ? null : session;
    // A reconnect resends what the transport had not committed. Updates
    // already read here are committed again without being applied twice.
    final resent = sequence != 0 && sequence <= _highWater;
    var applies = _applies(update, scope);
    var applied = update;
    if (update case AcpActivityUpdate(kind: 'subagent_update', :final fields)) {
      if (update.isOfRemovedSubagent) {
        _pass(frame, out);
        return true;
      }
      // The transport takes out of a historical announcement what describes
      // the child now, before the controller sees it.
      final historicalChild = message['historicalChild'] == true;
      if (sequence != 0 &&
          (historicalChild || sequence <= _handshakeHighWater)) {
        applied = AcpActivityUpdate({
          for (final MapEntry(:key, :value) in fields.entries)
            if (key != 'state' &&
                !(historicalChild &&
                    (key == 'cwd' || key == 'additionalDirectories')))
              key: value,
        });
      }
      // The controller drops an announcement it does not accept.
      final child = AcpJson.identifier(fields, 'sessionId');
      final rawPolicy = AcpJson.object(
        AcpJson.object(fields['_meta'])?['monkeyssh'],
      )?['permissionPolicy'];
      final restrictedPolicy = switch (rawPolicy) {
        'readOnly' => 'readOnly',
        'ask' => 'ask',
        _ => null,
      };
      final existingPolicy = child == null ? null : _restrictedChildren[child];
      final tightensPolicy =
          restrictedPolicy != null &&
          (existingPolicy == null ||
              (restrictedPolicy == 'readOnly' && existingPolicy != 'readOnly'));
      final answer = _answer;
      _answer = null;
      if (resent) {
        applies = false;
      } else if (child == null ||
          child.isEmpty ||
          child == sessionId ||
          child == session) {
        applies = false;
      } else if (answer != null &&
          answer.child == child &&
          answer.parent == session) {
        if (answer.adopt) {
          _children[child] = session;
          if (tightensPolicy) _restrictedChildren[child] = restrictedPolicy;
        }
        applies = answer.adopt;
      } else if (tightensPolicy) {
        _endRun(out);
        final query = _query = AcpChildSessionQuery(
          id: ++_queries,
          parent: session,
          child: child,
          requireApproval: true,
          permissionPolicy: restrictedPolicy,
        );
        out.add(query);
        return false;
      } else if (_children[child] case final parent?) {
        applies = parent == session;
      } else {
        _endRun(out);
        final query = _query = AcpChildSessionQuery(
          id: ++_queries,
          parent: session,
          child: child,
        );
        out.add(query);
        return false;
      }
    } else if (!applies) {
      if (update is AcpPlanUpdate && scope == null && !resent) {
        timeline.apply(applied, createSnapshot: false, recordTimestamps: false);
      }
      _pass(frame, out);
      return true;
    }
    if (applies && !resent) {
      try {
        timeline.apply(
          applied,
          createSnapshot: false,
          childSessionId: scope,
          recordTimestamps: false,
        );
      } on Object {
        // The controller reports what it cannot apply.
        stopReason = 'apply_failed';
        return false;
      }
      absorbedCount += 1;
    }
    if (sequence == 0) return true;
    if (sequence > _highWater) _highWater = sequence;
    if (_runFirst != null && sequence == _runLast + 1) {
      _runLast = sequence;
    } else {
      _endRun(out);
      _runFirst = sequence;
      _runLast = sequence;
    }
    return true;
  }

  /// The update in [data], the JSON-RPC message of a bridge output frame, if
  /// an absorber loading [sessionId] applies it to its timeline, with the
  /// child session it belongs to. `null` for everything it leaves to the
  /// transport. [childParents] maps each child session the load owns to the
  /// session that announced it.
  static ({AcpSessionUpdate update, String? child})? appliedUpdate(
    Map<Object?, Object?> data, {
    required String sessionId,
    required Map<String, String> childParents,
  }) {
    final owned = _ownedUpdate(
      data,
      sessionId: sessionId,
      childParents: childParents,
    );
    if (owned == null) return null;
    final (:update, :session) = owned;
    final scope = session == sessionId ? null : session;
    if (update case AcpActivityUpdate(kind: 'subagent_update', :final fields)) {
      final child = AcpJson.identifier(fields, 'sessionId');
      if (child == null ||
          childParents[child] != session ||
          update.isOfRemovedSubagent) {
        return null;
      }
    } else if (!_applies(update, scope)) {
      return null;
    }
    return (update: update, child: scope);
  }

  /// The update of a `session/update` notification in [data] for the loading
  /// session or one of its children, with the session it is for.
  static ({AcpSessionUpdate update, String session})? _ownedUpdate(
    Map<Object?, Object?> data, {
    required String sessionId,
    required Map<String, String> childParents,
  }) {
    if (data['jsonrpc'] != '2.0' ||
        data['method'] != 'session/update' ||
        data['id'] != null) {
      return null;
    }
    final params = AcpJson.object(data['params']);
    if (params == null) return null;
    final session = AcpJson.identifier(params, 'sessionId');
    if (session == null ||
        (session != sessionId && !childParents.containsKey(session))) {
      return null;
    }
    try {
      return (
        update: AcpSessionNotification.fromJson(AcpJson.immutableObject(params))
            .update,
        session: session,
      );
    } on Object {
      return null;
    }
  }

  /// Whether the controller applies [update] of the child session [scope],
  /// or of the loading session when that is `null`, to its timeline.
  static bool _applies(AcpSessionUpdate update, String? scope) =>
      switch (update) {
        AcpContentChunkUpdate() ||
        // A replayed message is a header with empty content and then its
        // text, and a header replaces what its message holds: applied after
        // the text it empties the message. Terminal updates and tool content
        // likewise build on the tool call before them.
        AcpMessageUpdate() ||
        AcpToolCallUpdate() ||
        AcpToolCallContentChunkUpdate() ||
        AcpTerminalUpdate() ||
        AcpTerminalOutputChunkUpdate() ||
        AcpActivityUpdate() => true,
        AcpCursorUpdate() || AcpSessionRewoundUpdate() => scope == null,
        AcpPlanUpdate() => scope != null,
        _ => false,
      };

  /// The highest output sequence whose update was applied to [timeline].
  int get absorbedThrough => _highWater;

  bool _fitsFrameLimit(String frame) =>
      frame.length * 3 <= maxFrameBytes ||
      utf8.encode(frame).length <= maxFrameBytes;

  static Map<String, Object?>? _decodeObject(String frame) {
    // The transport splits a frame's text on every line break and requires
    // exactly one non-blank line. JSON allows a bare CR between tokens.
    if (frame.contains('\r')) return null;
    try {
      final decoded = jsonDecode(frame);
      return decoded is Map<String, Object?> ? decoded : null;
    } on FormatException {
      return null;
    }
  }
}

/// A `session/load` whose transcript a worker isolate builds.
// ignore: one_member_abstracts
abstract interface class AcpHistoryLoad {
  /// Ends the worker if it is still reading. Completes once its timeline has
  /// been handed over, or reported lost.
  Future<void> finish();
}

/// Receives the timeline a worker built, just before the transport takes up
/// the bridge's output again. `null` means the worker died and the transport
/// has failed: what it had read cannot be recovered.
typedef AcpHistoryTimelineHandler = void Function(
  AcpTimelineBuilder? timeline,
  int absorbedCount,
);

/// Decides whether the loading session takes [child], which an update of
/// [parent] announced in the history, and records it if so. `null` leaves
/// the decision, and the rest of the load, to the controller's own handling
/// of that update: the worker then ends before it.
typedef AcpHistoryChildHandler = bool? Function(String parent, String child);

/// Starts a worker for the load of [sessionId] that [loadRequestId] began, or
/// returns `null` when the transport cannot run one now. [childParents] maps
/// each child session the controller owns to the session that announced it;
/// [onChildSession] is asked about every other child the history announces.
typedef AcpHistoryLoadStarter = AcpHistoryLoad? Function({
  required String sessionId,
  required Object loadRequestId,
  required int maxFrameBytes,
  required Map<String, String> childParents,
  required Map<String, AcpToolCallEntry> toolCallDefaults,
  required AcpHistoryTimelineHandler onTimeline,
  required AcpHistoryChildHandler onChildSession,
});

/// What the worker reports after reading one input.
final class AcpHistoryLoadBatch {
  /// Creates a batch.
  const AcpHistoryLoadBatch({
    required this.generation,
    required this.consumed,
    required this.items,
    required this.stopReason,
  });

  /// Channel generation of the input.
  final int generation;

  /// Whether this reports an input as read. False for an input the worker
  /// could not decode, which [AcpHistoryLoadWorker.finish] returns, and for
  /// the rest of an input that was reported read when it asked about a
  /// child session.
  final bool consumed;

  /// [AcpAbsorbedSequences], passthrough frames ([Uint8List]) and at most
  /// one [AcpChildSessionQuery], which then comes last, in order.
  final List<Object> items;

  /// Set once the worker stops reading. Later inputs are returned unread.
  final String? stopReason;
}

/// What a worker hands back when it ends.
final class AcpHistoryLoadResult {
  /// Creates a result.
  const AcpHistoryLoadResult({
    required this.timeline,
    required this.carry,
    required this.carryGeneration,
    required this.unread,
    required this.absorbedCount,
    required this.absorbedThrough,
    required this.stopReason,
    required this.cards,
  });

  /// The tool cards that the bridge may send changes to, as of [carry].
  final AcpCardLines? cards;

  /// The highest output sequence whose update is in [timeline]. A bridge
  /// that resends up to here after the worker ended is resending updates the
  /// timeline already has.
  final int absorbedThrough;

  /// The transcript the worker built.
  final AcpTimelineBuilder timeline;

  /// Wire bytes read from inputs of [carryGeneration] but not handled.
  final Uint8List carry;

  /// Channel generation [carry] belongs to.
  final int carryGeneration;

  /// Inputs the worker never read, in order.
  final List<AcpHistoryLoadInput> unread;

  /// Updates applied to [timeline].
  final int absorbedCount;

  /// Why the worker stopped reading before it was told to finish.
  final String? stopReason;
}

/// Runs an [AcpHistoryAbsorber] on its own isolate for one history load.
///
/// The isolate ends by handing its whole result over at once, so the built
/// timeline reaches the caller without being copied.
final class AcpHistoryLoadWorker {
  AcpHistoryLoadWorker._(this._onBatch, this._onLost);

  /// Starts a worker. [onBatch] is called once per input the worker has
  /// handled, in order. [onLost] is called if the isolate dies; everything
  /// given to it is then gone.
  factory AcpHistoryLoadWorker.start({
    required String bridgeId,
    required String sessionId,
    required Object loadRequestId,
    required void Function(AcpHistoryLoadBatch batch) onBatch,
    required void Function() onLost,
    Map<String, String> childParents = const {},
    Map<String, AcpToolCallEntry> toolCallDefaults = const {},
    int maxFrameBytes = monkeyMuxAcpBridgeMaxFrameBytes,
    bool connected = false,
    int handshakeHighWater = 0,
    AcpCardLines? cards,
  }) {
    final worker = AcpHistoryLoadWorker._(onBatch, onLost);
    worker._port.listen(worker._onMessage);
    worker._exitPort.listen((_) => worker._onExit());
    unawaited(
      Isolate.spawn<_WorkerSetup>(
        _workerMain,
        (
          reply: worker._port.sendPort,
          bridgeId: bridgeId,
          sessionId: sessionId,
          loadRequestId: loadRequestId,
          childParents: childParents,
          toolCallDefaults: toolCallDefaults,
          maxFrameBytes: maxFrameBytes,
          connected: connected,
          handshakeHighWater: handshakeHighWater,
          cards: cards,
        ),
        onExit: worker._exitPort.sendPort,
        debugName: 'acp-history-load',
      ).then<void>((_) {}, onError: (Object _) => worker._lose()),
    );
    return worker;
  }

  final void Function(AcpHistoryLoadBatch batch) _onBatch;
  final void Function() _onLost;
  final _port = ReceivePort('acp-history-load');
  final _exitPort = ReceivePort('acp-history-load-exit');
  final _result = Completer<AcpHistoryLoadResult?>();
  final _outbox = <Object>[];
  SendPort? _input;
  var _finishing = false;
  Timer? _exitGrace;

  /// Gives the worker one undecoded control line of the bridge stream.
  void addControlLine(Uint8List line, int generation) => _send([
    0,
    generation,
    TransferableTypedData.fromList([line]),
  ]);

  /// Gives the worker wire bytes the transport already decoded.
  void addWireBytes(Uint8List bytes, int generation) => _send([
    1,
    generation,
    TransferableTypedData.fromList([bytes]),
  ]);

  /// Tells the worker the bridge channel was replaced.
  void reset() => _send(const [2]);

  /// Answers the worker's [AcpChildSessionQuery] with that [id]: whether
  /// the controller took the child. The worker reads nothing until then.
  void answerChild(int id, {required bool adopt}) => _send([4, id, adopt]);

  /// Ends the worker. Completes with what it built and everything it left
  /// unread, or with `null` if the isolate died. Nothing may be added after.
  Future<AcpHistoryLoadResult?> finish() {
    if (!_finishing) {
      _send(const [3]);
      _finishing = true;
    }
    return _result.future;
  }

  void _send(Object message) {
    if (_finishing || _result.isCompleted) return;
    final input = _input;
    if (input == null) {
      _outbox.add(message);
    } else {
      input.send(message);
    }
  }

  void _onMessage(Object? message) {
    switch (message) {
      case final SendPort input:
        _input = input;
        _outbox
          ..forEach(input.send)
          ..clear();
      case final AcpHistoryLoadBatch batch:
        if (!_result.isCompleted) _onBatch(batch);
      case final AcpHistoryLoadResult result:
        _complete(result);
    }
  }

  void _onExit() {
    // The result is sent as the isolate exits. Give it a moment to arrive
    // before treating the exit as a crash.
    _exitGrace ??= Timer(const Duration(milliseconds: 200), _lose);
  }

  void _lose() {
    if (_result.isCompleted) return;
    _complete(null);
    _onLost();
  }

  void _complete(AcpHistoryLoadResult? result) {
    if (_result.isCompleted) return;
    _exitGrace?.cancel();
    _port.close();
    _exitPort.close();
    _result.complete(result);
  }
}

/// How many bytes at the end of [bytes] start a UTF-8 character without
/// finishing it.
int _incompleteUtf8Tail(Uint8List bytes) {
  final end = bytes.length;
  for (var back = 1; back <= 3 && back <= end; back++) {
    final byte = bytes[end - back];
    if (byte & 0xC0 == 0x80) continue;
    final length = byte >= 0xF0
        ? 4
        : byte >= 0xE0
        ? 3
        : byte >= 0xC0
        ? 2
        : 1;
    return length > back ? back : 0;
  }
  return 0;
}

typedef _WorkerSetup = ({
  SendPort reply,
  String bridgeId,
  String sessionId,
  Object loadRequestId,
  Map<String, String> childParents,
  Map<String, AcpToolCallEntry> toolCallDefaults,
  int maxFrameBytes,
  bool connected,
  int handshakeHighWater,
  AcpCardLines? cards,
});

void _workerMain(_WorkerSetup setup) {
  final absorber = AcpHistoryAbsorber(
    bridgeId: setup.bridgeId,
    sessionId: setup.sessionId,
    loadRequestId: setup.loadRequestId,
    childParents: setup.childParents,
    toolCallDefaults: setup.toolCallDefaults,
    maxFrameBytes: setup.maxFrameBytes,
    connected: setup.connected,
    handshakeHighWater: setup.handshakeHighWater,
    cards: setup.cards,
  );
  final unread = <AcpHistoryLoadInput>[];
  // Inputs that arrived while a child query was open, oldest first.
  final waiting = Queue<AcpHistoryLoadInput>();
  var carryGeneration = 0;
  // The start of a character whose other bytes are in the next wire input.
  var split = Uint8List(0);
  final port = ReceivePort('acp-history-load-input');
  setup.reply.send(port.sendPort);

  void read(AcpHistoryLoadInput input) {
    if (absorber.stopReason != null) {
      unread.add(input);
      return;
    }
    final items = <Object>[];
    String? text;
    try {
      if (!input.controlLine) {
        // Wire bytes are cut anywhere, also inside a character.
        final bytes = split.isEmpty
            ? input.bytes
            : (BytesBuilder(copy: false)
                    ..add(split)
                    ..add(input.bytes))
                  .takeBytes();
        final whole = bytes.length - _incompleteUtf8Tail(bytes);
        text = utf8.decode(Uint8List.sublistView(bytes, 0, whole));
        split = Uint8List.fromList(Uint8List.sublistView(bytes, whole));
      } else if (split.isNotEmpty) {
        // A control line carries whole text: the cut character is invalid.
        text = null;
      } else if (jsonDecode(utf8.decode(input.bytes)) case {
        'type': 'acp_stream_data',
        'data': final String data,
      }) {
        text = data;
      }
    } on FormatException {
      text = null;
    }
    if (text == null) {
      // Not what the transport said it was. It decodes this one itself.
      absorber.stopReason = 'undecodable_input';
      unread.add(input);
    } else {
      carryGeneration = input.generation;
      absorber.addWireText(text, items);
    }
    setup.reply.send(
      AcpHistoryLoadBatch(
        generation: input.generation,
        consumed: text != null,
        items: items,
        stopReason: absorber.stopReason,
      ),
    );
  }

  port.listen((message) {
    final fields = message! as List<Object?>;
    switch (fields[0]) {
      case 2:
        absorber.reset();
        split = Uint8List(0);
        // What waited on a query came from the channel that was lost.
        while (waiting.isNotEmpty) {
          setup.reply.send(
            AcpHistoryLoadBatch(
              generation: waiting.removeFirst().generation,
              consumed: true,
              items: const [],
              stopReason: null,
            ),
          );
        }
        return;
      case 3:
        port.close();
        Isolate.exit(
          setup.reply,
          AcpHistoryLoadResult(
            timeline: absorber.timeline,
            carry:
                (BytesBuilder(copy: false)
                      ..add(utf8.encode(absorber.takeCarry()))
                      ..add(split))
                    .takeBytes(),
            carryGeneration: carryGeneration,
            unread: [...unread, ...waiting],
            absorbedCount: absorber.absorbedCount,
            absorbedThrough: absorber.absorbedThrough,
            stopReason: absorber.stopReason,
            cards: absorber.cards,
          ),
        );
      case 4:
        if (absorber.childQuery?.id != fields[1]) return;
        // The rest of the input that asked, which was reported read then.
        final items = <Object>[];
        absorber.resolveChild(
          fields[1]! as int,
          items,
          adopt: fields[2]! as bool,
        );
        setup.reply.send(
          AcpHistoryLoadBatch(
            generation: carryGeneration,
            consumed: false,
            items: items,
            stopReason: absorber.stopReason,
          ),
        );
        while (waiting.isNotEmpty && absorber.childQuery == null) {
          read(waiting.removeFirst());
        }
        return;
    }
    final input = (
      controlLine: fields[0] == 0,
      generation: fields[1]! as int,
      bytes: (fields[2]! as TransferableTypedData).materialize().asUint8List(),
    );
    if (absorber.childQuery != null) {
      waiting.add(input);
    } else {
      read(input);
    }
  });
}
