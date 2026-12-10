import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/acp_attachment.dart';
import '../models/acp_session_keys.dart';

/// In-memory composer context queued for an ACP session (for example from a
/// terminal command block's "Fix with Agent" action).
///
/// Never persisted to disk or logged to diagnostics.
@immutable
final class AcpPendingComposerContext {
  /// Creates a pending composer context payload.
  const AcpPendingComposerContext({
    this.promptText = '',
    this.attachments = const <AcpAttachmentCandidate>[],
  });

  /// Starter prompt text to populate in the composer.
  final String promptText;

  /// Structured attachments to add to the composer.
  final List<AcpAttachmentCandidate> attachments;

  /// Whether this context carries anything to inject.
  bool get isEmpty => promptText.trim().isEmpty && attachments.isEmpty;
}

/// Manages ephemeral, in-memory pending composer contexts keyed by
/// [AcpSessionKey].
final acpPendingComposerContextProvider =
    NotifierProvider<
      AcpPendingComposerContextNotifier,
      Map<AcpSessionKey, AcpPendingComposerContext>
    >(AcpPendingComposerContextNotifier.new);

/// Notifier holding pending composer context payloads until [AgentChatScreen]
/// mounts or activates the target session and consumes them.
final class AcpPendingComposerContextNotifier
    extends Notifier<Map<AcpSessionKey, AcpPendingComposerContext>> {
  @override
  Map<AcpSessionKey, AcpPendingComposerContext> build() =>
      const <AcpSessionKey, AcpPendingComposerContext>{};

  /// Queues [context] for [sessionKey], replacing any older unconsumed entry
  /// for the same session.
  void enqueue(AcpSessionKey sessionKey, AcpPendingComposerContext context) {
    if (context.isEmpty) return;
    state = Map<AcpSessionKey, AcpPendingComposerContext>.unmodifiable({
      ...state,
      sessionKey: context,
    });
  }

  /// Transfers any pending context when a provisional session key transitions
  /// to a concrete remote bridge/session key.
  void rekey(AcpSessionKey previousKey, AcpSessionKey nextKey) {
    if (previousKey == nextKey) return;
    final pending = state[previousKey];
    if (pending == null) return;
    final next = Map<AcpSessionKey, AcpPendingComposerContext>.of(state)
      ..remove(previousKey)
      ..[nextKey] = pending;
    state = Map<AcpSessionKey, AcpPendingComposerContext>.unmodifiable(next);
  }

  AcpSessionKey? _matchingKey(AcpSessionKey sessionKey) {
    if (state.containsKey(sessionKey)) return sessionKey;
    if (sessionKey.bridgeId.isNotEmpty) {
      for (final key in state.keys) {
        if (key.hostId == sessionKey.hostId &&
            key.providerId == sessionKey.providerId &&
            key.bridgeId == sessionKey.bridgeId &&
            (key.acpSessionId.isEmpty || sessionKey.acpSessionId.isEmpty)) {
          return key;
        }
      }
    }
    return null;
  }

  /// Returns the pending context for [sessionKey] without removing it, if any.
  AcpPendingComposerContext? peek(AcpSessionKey sessionKey) {
    final matchedKey = _matchingKey(sessionKey);
    return matchedKey == null ? null : state[matchedKey];
  }

  /// Atomically removes and returns the pending context for [sessionKey], if
  /// any. Also matches by `(hostId, bridgeId, providerId)` when a session
  /// rekeyed from an empty provisional `acpSessionId`.
  AcpPendingComposerContext? consume(AcpSessionKey sessionKey) {
    final matchedKey = _matchingKey(sessionKey);
    if (matchedKey == null) return null;
    final value = state[matchedKey];
    final next = Map<AcpSessionKey, AcpPendingComposerContext>.of(state)
      ..remove(matchedKey);
    state = Map<AcpSessionKey, AcpPendingComposerContext>.unmodifiable(next);
    return value;
  }

  /// Clears any unconsumed entry for [sessionKey].
  void clear(AcpSessionKey sessionKey) {
    if (!state.containsKey(sessionKey)) return;
    final next = Map<AcpSessionKey, AcpPendingComposerContext>.of(state)
      ..remove(sessionKey);
    state = Map<AcpSessionKey, AcpPendingComposerContext>.unmodifiable(next);
  }
}
