import 'package:monkeyssh/domain/models/acp_updates.dart';

/// A text chunk of the message [id], decoded from the wire. [kind] is its
/// `sessionUpdate`, such as `agent_message_chunk`.
AcpSessionUpdate acpChunk(String kind, String id, String text) =>
    AcpSessionUpdate.fromJson({
      'sessionUpdate': kind,
      'messageId': id,
      'content': {'type': 'text', 'text': text},
    });
