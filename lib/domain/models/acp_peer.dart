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

/// What another device sharing the chat sent the agent.
@immutable
final class AcpPeerPrompt {
  /// Creates a prompt.
  const AcpPeerPrompt({
    required this.sessionId,
    required this.content,
    this.requestId,
  });

  /// Session the prompt went to.
  final String sessionId;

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
    return AcpPeerPrompt(
      sessionId: sessionId,
      content: content,
      requestId: requestId is String || requestId is int ? requestId : null,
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
