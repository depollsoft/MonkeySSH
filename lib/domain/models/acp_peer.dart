import 'package:flutter/foundation.dart';

import 'acp_content.dart';
import 'acp_json.dart';

/// Bridge notification that another device sharing the chat sent the agent a
/// prompt or a steer.
const kAcpPeerPromptMethod = 'monkeyssh/peer/prompt';

/// Bridge notification that a request the agent made needs no answer from
/// this device: another device sharing the chat answered it, or serves it
/// now.
const kAcpPeerRequestResolvedMethod = 'monkeyssh/peer/request_resolved';

/// Bridge notification that the agent declined a steer another device sent,
/// which was announced as a prompt. That device keeps it to send later.
const kAcpPeerPromptWithdrawnMethod = 'monkeyssh/peer/prompt_withdrawn';

/// Bridge notification of the prompts waiting in a session's queue, in place
/// of what the bridge said before. A prompt sent while a turn runs waits in
/// the bridge, which sends it when the turn ends, so every device sharing the
/// chat shows and can change the same queue.
const kAcpQueueMethod = 'monkeyssh/queue';

/// Bridge notification answering one change this client made to a queue.
const kAcpQueueReplyMethod = 'monkeyssh/queue/reply';

/// Bridge notification of how the turn of a prompt it sent from a queue
/// ended. No client sent that prompt, so none is answered by the agent.
const kAcpQueueDoneMethod = 'monkeyssh/queue/done';

/// How many prompts wait in one session's queue.
const _maxQueuedPrompts = 16;

/// A prompt waiting in a session's queue on the bridge.
@immutable
final class AcpSharedQueuedPrompt {
  /// Creates a queued prompt.
  AcpSharedQueuedPrompt({
    required this.id,
    required this.revision,
    List<AcpContentBlock>? content,
    this.heldElsewhere = false,
  }) : content = content == null
           ? null
           : List<AcpContentBlock>.unmodifiable(content);

  /// Names the prompt. The client that queued it chose it.
  final String id;

  /// Changes whenever [content] does.
  final int revision;

  /// What the bridge will send, or `null` when the bridge left it out
  /// because this client has that revision already.
  final List<AcpContentBlock>? content;

  /// Whether another device's user is editing the prompt.
  final bool heldElsewhere;

  /// This prompt with [content] filled in.
  AcpSharedQueuedPrompt withContent(List<AcpContentBlock> content) =>
      AcpSharedQueuedPrompt(
        id: id,
        revision: revision,
        content: content,
        heldElsewhere: heldElsewhere,
      );
}

/// The prompts waiting in one session's queue, in the order the bridge will
/// send them.
@immutable
final class AcpSharedQueue {
  /// Creates a session's queue.
  AcpSharedQueue({
    required this.sessionId,
    required List<AcpSharedQueuedPrompt> prompts,
  }) : prompts = List<AcpSharedQueuedPrompt>.unmodifiable(prompts);

  /// Session the prompts wait for.
  final String sessionId;

  /// The waiting prompts. Empty when nothing waits.
  final List<AcpSharedQueuedPrompt> prompts;

  /// Parses notification params, or returns `null` when they are malformed.
  /// A prompt that is malformed is left out.
  static AcpSharedQueue? tryFromJson(AcpJsonMap json) {
    final sessionId = json['sessionId'];
    final rawPrompts = json['prompts'];
    if (sessionId is! String || sessionId.isEmpty || rawPrompts is! List) {
      return null;
    }
    final prompts = <AcpSharedQueuedPrompt>[];
    final ids = <String>{};
    for (final rawPrompt in rawPrompts) {
      if (prompts.length == _maxQueuedPrompts) break;
      final prompt = AcpJson.object(rawPrompt);
      final id = prompt?['id'];
      final revision = prompt?['rev'];
      final rawContent = prompt?['prompt'];
      if (prompt == null ||
          id is! String ||
          id.isEmpty ||
          revision is! int ||
          (rawContent != null && rawContent is! List) ||
          !ids.add(id)) {
        continue;
      }
      try {
        prompts.add(
          AcpSharedQueuedPrompt(
            id: id,
            revision: revision,
            content: rawContent == null
                ? null
                : AcpJson.objectList(rawContent, AcpContentBlock.fromJson),
            heldElsewhere: prompt['held'] == true,
          ),
        );
      } on Object {
        ids.remove(id);
      }
    }
    return AcpSharedQueue(sessionId: sessionId, prompts: prompts);
  }
}

/// The bridge's answer to a change this client made to a queue.
@immutable
final class AcpQueueReply {
  /// Creates an answer.
  const AcpQueueReply({required this.ref, required this.ok, this.reason});

  /// The reference the client gave its change.
  final String ref;

  /// Whether the bridge made the change.
  final bool ok;

  /// Why not, when it did not: `full`, `gone` for a prompt that is no longer
  /// queued, `held` for one another device is editing, or `invalid`.
  final String? reason;

  /// Parses notification params, or returns `null` when they are malformed.
  static AcpQueueReply? tryFromJson(AcpJsonMap json) {
    final ref = json['ref'];
    final ok = json['ok'];
    final reason = json['reason'];
    if (ref is! String || ref.isEmpty || ok is! bool) return null;
    return AcpQueueReply(
      ref: ref,
      ok: ok,
      reason: reason is String && reason.isNotEmpty ? reason : null,
    );
  }
}

/// How the turn of a prompt the bridge sent from a queue ended.
@immutable
final class AcpQueueDone {
  /// Creates an outcome.
  const AcpQueueDone({
    required this.sessionId,
    required this.id,
    required this.requestId,
    this.result,
    this.error,
    this.busy = false,
  });

  /// Session the prompt was for.
  final String sessionId;

  /// [AcpSharedQueuedPrompt.id] of the prompt.
  final String id;

  /// [AcpPeerPrompt.requestId] of the request that carried it.
  final Object requestId;

  /// The agent's answer, when the turn ended without an error.
  final AcpJsonMap? result;

  /// The agent's JSON-RPC error, when it answered with one.
  final AcpJsonMap? error;

  /// Whether another prompt of the session, such as a steer, still runs.
  final bool busy;

  /// Parses notification params, or returns `null` when they are malformed.
  static AcpQueueDone? tryFromJson(AcpJsonMap json) {
    final sessionId = json['sessionId'];
    final id = json['id'];
    final requestId = json['requestId'];
    final result = AcpJson.object(json['result']);
    final error = AcpJson.object(json['error']);
    if (sessionId is! String ||
        sessionId.isEmpty ||
        id is! String ||
        id.isEmpty ||
        (requestId is! String && requestId is! int) ||
        (result == null) == (error == null)) {
      return null;
    }
    return AcpQueueDone(
      sessionId: sessionId,
      id: id,
      requestId: requestId!,
      result: result,
      error: error,
      busy: json['busy'] == true,
    );
  }
}

/// What another device sharing the chat sent the agent, or the bridge sent
/// from the session's queue.
@immutable
final class AcpPeerPrompt {
  /// Creates a prompt.
  const AcpPeerPrompt({
    required this.sessionId,
    required this.content,
    this.requestId,
    this.queueId,
  });

  /// Session the prompt went to.
  final String sessionId;

  /// [AcpSharedQueuedPrompt.id] of the queued prompt this was, for one the
  /// bridge sent from the session's queue.
  final String? queueId;

  /// JSON-RPC ID of the request that carried the prompt, a string or an
  /// integer, which a later [AcpPeerPromptWithdrawn] names.
  final Object? requestId;

  /// What the agent was sent. A block too large for the notification, such
  /// as a big image, is left out, so a prompt of only such blocks is empty.
  final List<AcpContentBlock> content;

  /// Parses notification params, or returns `null` when they are malformed.
  static AcpPeerPrompt? tryFromJson(AcpJsonMap json) {
    final sessionId = json['sessionId'];
    if (sessionId is! String || sessionId.isEmpty) return null;
    final List<AcpContentBlock> content;
    try {
      content = AcpJson.objectList(json['prompt'], AcpContentBlock.fromJson);
    } on Object {
      return null;
    }
    final requestId = json['requestId'];
    final queueId = json['queueId'];
    return AcpPeerPrompt(
      sessionId: sessionId,
      content: content,
      requestId: requestId is String || requestId is int ? requestId : null,
      queueId: queueId is String && queueId.isNotEmpty ? queueId : null,
    );
  }
}

/// A steer another device sent that the agent declined, or a prompt or steer
/// of its that the agent never got.
@immutable
final class AcpPeerPromptWithdrawn {
  /// Creates a withdrawal.
  const AcpPeerPromptWithdrawn({
    required this.sessionId,
    required this.requestId,
  });

  /// Session the prompt or steer was for.
  final String sessionId;

  /// [AcpPeerPrompt.requestId] of the prompt or steer.
  final Object requestId;

  /// Parses notification params, or returns `null` when they are malformed.
  static AcpPeerPromptWithdrawn? tryFromJson(AcpJsonMap json) {
    final sessionId = json['sessionId'];
    final requestId = json['requestId'];
    if (sessionId is! String ||
        sessionId.isEmpty ||
        (requestId is! String && requestId is! int)) {
      return null;
    }
    return AcpPeerPromptWithdrawn(sessionId: sessionId, requestId: requestId!);
  }
}
