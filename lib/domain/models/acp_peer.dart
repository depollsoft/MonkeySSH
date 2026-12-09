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

/// What another device sharing the chat sent the agent.
@immutable
final class AcpPeerPrompt {
  /// Creates a prompt.
  const AcpPeerPrompt({required this.sessionId, required this.content});

  /// Session the prompt went to.
  final String sessionId;

  /// What the agent was sent. A block too large for the notification, such
  /// as a big image, is left out.
  final List<AcpContentBlock> content;

  /// Parses notification params, or returns `null` when they are malformed
  /// or carry nothing to show.
  static AcpPeerPrompt? tryFromJson(AcpJsonMap json) {
    final sessionId = json['sessionId'];
    if (sessionId is! String || sessionId.isEmpty) return null;
    final List<AcpContentBlock> content;
    try {
      content = AcpJson.objectList(json['prompt'], AcpContentBlock.fromJson);
    } on Object {
      return null;
    }
    if (content.isEmpty) return null;
    return AcpPeerPrompt(sessionId: sessionId, content: content);
  }
}
