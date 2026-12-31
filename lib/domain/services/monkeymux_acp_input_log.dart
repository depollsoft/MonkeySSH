import 'dart:collection';
import 'dart:typed_data';

import '../models/acp_peer.dart';
import 'acp_json_rpc_connection.dart' show acpCancelRequestMethod;

const _promptMethod = 'session/prompt';
const _steerMethod = '_session/steering';
const _cancelMethod = 'session/cancel';

/// Whether [message] says that a turn is over whose prompt was answered as soon
/// as the agent had it.
bool isAcpIdleUpdate(Map<Object?, Object?> message) =>
    message['method'] == 'session/update' &&
    switch (message['params']) {
      {'update': {'sessionUpdate': 'state_update', 'state': 'idle'}} => true,
      _ => false,
    };

/// One input frame for a MonkeyMux bridge, with what its message is about.
final class MonkeyMuxAcpInputFrame {
  /// Creates a frame encoded as [bytes] or as [text], for [message].
  factory MonkeyMuxAcpInputFrame(
    Map<Object?, Object?> message, {
    required int byteLength,
    Uint8List? bytes,
    String? text,
  }) {
    final params = message['params'];
    final sessionId = params is Map ? params['sessionId'] : null;
    final method = message['method'];
    return MonkeyMuxAcpInputFrame._(
      bytes: bytes,
      text: text,
      byteLength: byteLength,
      method: method is String ? method : null,
      id: method == acpCancelRequestMethod && params is Map
          ? params['requestId']
          : message['id'],
      sessionId: sessionId is String ? sessionId : null,
    );
  }

  MonkeyMuxAcpInputFrame._({
    required this.bytes,
    required this.text,
    required this.byteLength,
    required this.method,
    required this.id,
    required this.sessionId,
  });

  /// The encoded frame, unless it is in [text].
  final Uint8List? bytes;

  /// The encoded frame, unless it is in [bytes].
  final String? text;

  /// Encoded size.
  final int byteLength;

  /// JSON-RPC method, or `null` for an answer to a request of the agent.
  final String? method;

  /// The request this frame makes, answers or withdraws.
  final Object? id;

  /// The session the message names, if any.
  final String? sessionId;

  /// Its place among the input frames of the channel it was written to.
  int index = 0;

  /// Whether the chat moved on since: it would do something else now than what
  /// the user meant.
  bool outdated = false;

  /// An untracked reply might end another chat. A rejected insertion
  /// can also leave the turn active. Check the session after replay.
  bool checkTurnBeforeCancel = false;

  /// Whether this is a request that waits for an answer.
  bool get isRequest =>
      method != null && method != acpCancelRequestMethod && id != null;

  /// Whether this is an answer to a request of the agent.
  bool get isAnswer => method == null && id != null;

  /// Whether this stops a turn.
  bool get isCancel => method == _cancelMethod;

  /// Whether this was meant for the conversation as it stood.
  bool get dependsOnTurn =>
      isCancel ||
      method == _promptMethod ||
      method == _steerMethod ||
      method == 'session/rewind';

  /// The session and JSON-RPC request id of the prompt this carries, if any.
  ({String sessionId, Object requestId})? get prompt =>
      switch ((method, sessionId, id)) {
        (_promptMethod, final sessionId?, final requestId?) => (
          sessionId: sessionId,
          requestId: requestId,
        ),
        _ => null,
      };
}

/// The input frames that a bridge is not known to have taken.
///
/// What was written to a channel just before it dropped may never have
/// arrived, and nobody says so: the agent does not answer what it did not get.
/// The bridge counts the frames it takes from a connection and gives that
/// count in its next hello. This keeps the frames until then, and after it
/// those the bridge did not take, which can go out again without anything
/// running twice.
final class MonkeyMuxAcpInputLog {
  // Written to the current channel.
  final _written = Queue<MonkeyMuxAcpInputFrame>();
  // Lost with an earlier channel.
  final _untaken = Queue<MonkeyMuxAcpInputFrame>();
  var _unconfirmedBytes = 0;
  var _unconfirmedFrames = 0;

  /// After this much input that nothing confirmed, the bridge is asked, so
  /// that a photo is not kept in memory until the agent has finished with it.
  static const _confirmBytes = 64 * 1024;
  static const _confirmFrames = 32;

  /// Whether the bridge is known to have everything.
  bool get isEmpty => _written.isEmpty && _untaken.isEmpty;

  /// How many frames the bridge is known not to have taken.
  int get untakenCount => _untaken.length;

  /// Whether enough was written to ask the bridge whether it has it.
  bool get wantsConfirmation =>
      _unconfirmedBytes >= _confirmBytes ||
      _unconfirmedFrames >= _confirmFrames;

  /// Records that [frame] was written as input [index] of the channel.
  void wrote(MonkeyMuxAcpInputFrame frame, int index) {
    frame.index = index;
    _written.add(frame);
    _unconfirmedBytes += frame.byteLength;
    _unconfirmedFrames += 1;
  }

  /// Records that the bridge was asked something behind the last frame. It
  /// reads in order, so its answer confirms them all.
  void askedForConfirmation() {
    _unconfirmedBytes = 0;
    _unconfirmedFrames = 0;
  }

  /// Records that the bridge read the first [count] frames of the channel.
  void confirmed(int count) {
    while (_written.isNotEmpty && _written.first.index < count) {
      _written.removeFirst();
    }
  }

  /// Settles the channel that dropped. The bridge took [taken] frames from it,
  /// or does not know. Then nothing of it may be sent again.
  void channelSettled(int? taken) {
    if (taken != null) {
      confirmed(taken);
      _untaken.addAll(_written);
    }
    _written.clear();
    askedForConfirmation();
  }

  /// Takes note of a [message] from the bridge that makes frames here, or among
  /// the [waiting] ones, mean something else.
  ///
  /// [endedTurn] tells that it ended a turn, which was one of [endedSession] or
  /// of a session not known.
  void observe(
    Map<Object?, Object?> message, {
    required Iterable<MonkeyMuxAcpInputFrame> waiting,
    bool endedTurn = false,
    String? endedSession,
  }) {
    final method = message['method'];
    void outdate(bool Function(MonkeyMuxAcpInputFrame frame) concerns) {
      for (final frame in _written.followedBy(_untaken).followedBy(waiting)) {
        if (concerns(frame)) frame.outdated = true;
      }
    }

    final params = message['params'];
    final session = params is Map ? params['sessionId'] : null;
    switch (method) {
      case null:
        final id = message['id'];
        for (final frame in _written) {
          if (!frame.isRequest || frame.id != id) continue;
          confirmed(frame.index + 1);
          break;
        }
        if (endedTurn) {
          for (final frame
              in _written.followedBy(_untaken).followedBy(waiting)) {
            if (!frame.isCancel ||
                (endedSession != null && frame.sessionId != endedSession)) {
              continue;
            }
            if (endedSession == null || message['error'] != null) {
              frame.checkTurnBeforeCancel = true;
            } else {
              frame.outdated = true;
            }
          }
        }
      case 'session/update':
        if (isAcpIdleUpdate(message)) {
          outdate((frame) => frame.isCancel && frame.sessionId == session);
        }
      case kAcpPeerPromptMethod:
        // Someone else's turn begins, or a queued message's. A prompt written
        // before it, and a rewind to a point before it, no longer fit either.
        outdate((frame) => frame.dependsOnTurn && frame.sessionId == session);
      case kAcpQueueDoneMethod:
        outdate((frame) => frame.isCancel && frame.sessionId == session);
      case kAcpPeerRequestResolvedMethod || acpCancelRequestMethod:
        final id = params is Map ? params['requestId'] : null;
        outdate((frame) => frame.isAnswer && frame.id == id);
      default:
        // The agent uses the id again, so its earlier request is over.
        final id = message['id'];
        if (id != null) outdate((frame) => frame.isAnswer && frame.id == id);
    }
  }

  /// Records that the bridge no longer has all that happened since. Another
  /// turn may have begun, so no prompt goes out into it. A stop still does: a
  /// turn that says that much is most likely the one it was meant for.
  void missedEvents(Iterable<MonkeyMuxAcpInputFrame> waiting) {
    for (final frame in _untaken.followedBy(waiting)) {
      if (frame.dependsOnTurn && !frame.isCancel) frame.outdated = true;
    }
  }

  /// Takes the frames that are to be sent now, oldest first: those the bridge
  /// did not take that still mean the same, then the [waiting] ones, which were
  /// never written.
  ///
  /// [isWaiting] tells whether a request still waits for its answer, and
  /// [maySendAgain] whether one that was lost may go out as well.
  /// [hasOpenTurn] tells whether a turn of a session runs that the bridge
  /// knows. [onDropped] gets each request that is not sent.
  List<MonkeyMuxAcpInputFrame> release(
    Iterable<MonkeyMuxAcpInputFrame> waiting, {
    required bool Function(Object requestId) isWaiting,
    required bool Function(Object requestId) maySendAgain,
    required bool Function(String sessionId) hasOpenTurn,
    required void Function(Object requestId) onDropped,
  }) {
    final frames = [..._untaken, ...waiting];
    final untakenCount = _untaken.length;
    _untaken.clear();
    final dropped = <MonkeyMuxAcpInputFrame>{};
    final droppedRequests = <Object>{};
    final laterCancels = <String?, List<MonkeyMuxAcpInputFrame>>{};
    for (var index = frames.length - 1; index >= 0; index--) {
      final frame = frames[index];
      final untaken = index < untakenCount;
      if (!frame.isRequest) {
        if (frame.isCancel) (laterCancels[frame.sessionId] ??= []).add(frame);
        if (frame.outdated ||
            (frame.checkTurnBeforeCancel &&
                (frame.sessionId == null || !hasOpenTurn(frame.sessionId!)))) {
          dropped.add(frame);
        }
        continue;
      }
      final isPrompt = frame.prompt != null;
      // A prompt that was never written still waits for its first try, and
      // makes a turn of its own if another one began.
      final stops = isPrompt || frame.method == _steerMethod
          ? laterCancels[frame.sessionId]
          : null;
      // Nothing is left to stop, unless a turn ran before that prompt.
      if (stops != null && isPrompt && !hasOpenTurn(frame.sessionId!)) {
        dropped.addAll(stops);
      }
      final isDropped =
          !isWaiting(frame.id!) ||
          stops != null ||
          (frame.outdated && (untaken || !isPrompt)) ||
          (untaken && !maySendAgain(frame.id!));
      if (isDropped) {
        dropped.add(frame);
        droppedRequests.add(frame.id!);
      }
    }
    frames.removeWhere(
      (frame) =>
          dropped.contains(frame) ||
          (frame.method == acpCancelRequestMethod &&
              droppedRequests.contains(frame.id)),
    );
    droppedRequests.toList().reversed.forEach(onDropped);
    return frames;
  }

  /// Forgets every frame, and reports the requests the bridge did not take.
  void abandon(void Function(Object requestId) onDropped) {
    final untaken = [..._untaken];
    _written.clear();
    _untaken.clear();
    for (final frame in untaken) {
      if (frame.isRequest) onDropped(frame.id!);
    }
  }
}
