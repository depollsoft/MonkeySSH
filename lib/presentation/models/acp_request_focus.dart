import 'package:flutter/foundation.dart';

import '../../domain/models/acp_elicitation.dart';
import '../../domain/models/acp_session_state.dart';
import '../../domain/models/connection_attention.dart';

/// Kind of decision shown above the chat composer.
enum AcpDecisionKind {
  /// A tool needs permission.
  permission,

  /// A file write needs approval.
  write,

  /// A choice or form needs an answer.
  question,

  /// A browser step is still outstanding.
  browser;

  /// Shared ordering and visual treatment with connection badges.
  AttentionReason get reason => switch (this) {
    permission || write => AttentionReason.permission,
    question || browser => AttentionReason.input,
  };
}

/// In-memory reference to one card in the chat's pending panel. Only the
/// session travels in the URL. The time distinguishes reused request IDs.
@immutable
final class AcpRequestFocus {
  const AcpRequestFocus._(
    this.anchor,
    this.since,
    this.kind, {
    this.shared = false,
  });

  /// A permission can also be a single-choice interaction.
  factory AcpRequestFocus.permission(AcpPendingPermission request) =>
      AcpRequestFocus._(
        'session:${request.sessionId}:${request.requestKey}',
        request.requestedAt,
        request.isInteraction
            ? AcpDecisionKind.question
            : AcpDecisionKind.permission,
      );

  /// A file write, without the path or contents.
  factory AcpRequestFocus.write(AcpPendingWrite request) => AcpRequestFocus._(
    'write:${request.sessionId}:${request.requestKey}',
    request.requestedAt,
    AcpDecisionKind.write,
  );

  /// A question, without the form or prompt.
  factory AcpRequestFocus.question(AcpSessionElicitation request) =>
      AcpRequestFocus._(
        'elicitation:${request.requestKey}',
        request.requestedAt,
        AcpDecisionKind.question,
        shared: request.isRequestScoped,
      );

  /// A browser step, without the URL.
  factory AcpRequestFocus.browser(AcpAwaitingElicitation request) =>
      AcpRequestFocus._(
        'elicitation-awaiting:${request.elicitationId}',
        request.acceptedAt,
        AcpDecisionKind.browser,
        shared: request.sessionId == null,
      );

  /// The same stable key the ongoing activity list uses to reveal a card.
  final String anchor;

  /// When this instance of the request was first seen.
  final DateTime since;

  /// What the user needs to do.
  final AcpDecisionKind kind;

  /// Whether every fork on the bridge shows this request-scoped card.
  final bool shared;

  /// Decisions mirrored from the bridge's capability registry.
  static Iterable<AcpRequestFocus> pending(AcpSessionState session) sync* {
    yield* session.pendingPermissions.map(AcpRequestFocus.permission);
    yield* session.pendingWrites.map(AcpRequestFocus.write);
    yield* session.pendingElicitations.map(AcpRequestFocus.question);
    yield* session.awaitingElicitations.map(AcpRequestFocus.browser);
  }

  @override
  bool operator ==(Object other) =>
      other is AcpRequestFocus &&
      other.anchor == anchor &&
      other.since == since &&
      other.kind == kind &&
      other.shared == shared;

  @override
  int get hashCode => Object.hash(anchor, since, kind, shared);
}
