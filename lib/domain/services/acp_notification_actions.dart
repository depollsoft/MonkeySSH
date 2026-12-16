import '../models/acp_client_capabilities.dart';
import '../models/acp_elicitation.dart';
import '../models/acp_session_keys.dart';
import '../models/acp_updates.dart';
import '../models/host_notifications.dart';
import 'acp_json_rpc_connection.dart';
import 'acp_notification_buttons.dart';
import 'acp_question_preview.dart';
import 'acp_session_manager.dart';
import 'agent_notification_privacy.dart';
import 'local_notification_service.dart';

/// Never show a provider's raw kind or offer a blind permission button.
String? acpNotificationToolLabel(AcpToolKind? kind) => switch (kind) {
  AcpToolKind.read => 'Read',
  AcpToolKind.edit => 'Edit',
  AcpToolKind.delete => 'Delete',
  AcpToolKind.move => 'Move',
  AcpToolKind.search => 'Search',
  AcpToolKind.execute => 'Execute',
  AcpToolKind.fetch => 'Fetch',
  _ => null,
};

/// A local alert's window owner at the instant the request arrived.
typedef AcpNotificationWindow = ({
  String sessionName,
  String windowId,
  NotificationRoute route,
});

/// One local notification's link to a card. Only a random reference to this
/// object goes in the payload. Neither a cold start nor a remote push can
/// reconstruct an answer from a provider's reusable JSON-RPC id.
final class AcpNotificationDecision {
  /// Captures the live responder without keeping the request content alive.
  AcpNotificationDecision({
    required this.payload,
    required this.window,
    required this.key,
    required this.requestKey,
    required this.cardKey,
    required AcpPendingClientRequest? pending,
    required this.options,
    required this.revision,
  }) : _responder = pending == null ? null : WeakReference(pending.request) {
    final preview = options.previews ? acpQuestionPreview(pending) : null;
    _eligible = preview != null;
    _canReply = preview?.canReply == true;
  }

  /// Only the device choice and identity are retained, never the question.
  final AgentAlertOptions options;

  /// Mutation generation at posting, checked again after device unlock.
  final int revision;
  late final bool _eligible;
  late final bool _canReply;

  /// Read the exact pending question only while building the notification.
  String? preview(AcpSessionManager manager) {
    if (!_eligible || _consumed) return null;
    final pending = manager.liveNotificationRequest(key, requestKey);
    if (pending is! AcpPendingElicitation ||
        !identical(pending.request, _responder?.target)) {
      return null;
    }
    return acpQuestionPreview(pending)?.question;
  }

  /// Session, window, kind and one-off reference posted to the OS.
  final AcpNotificationPayload payload;

  /// Local window owner captured before posting, never placed in the payload.
  final AcpNotificationWindow? window;

  /// Exact chat that displayed the request.
  final AcpSessionKey key;

  /// Local registry decision key, never the reusable wire id.
  final String requestKey;

  /// Stable key used by the chat's existing scroll-to-request affordance.
  final String cardKey;

  /// Buttons offered at posting time.
  AcpNotificationButtons get buttons =>
      _eligible && options.quickReply && !_consumed && _canReply
      ? AcpNotificationButtons.input
      : AcpNotificationButtons.review;
  final WeakReference<AcpJsonRpcServerRequest>? _responder;
  bool _consumed = false;
  bool _focused = false;

  /// Consume the scroll target only once, even across chat remounts.
  String? takeCard() {
    if (_focused) return null;
    _focused = true;
    return cardKey;
  }

  /// Whether the OS alert can still offer a direct answer.
  bool get isActionable => !_consumed && _eligible;

  /// Permanently disarm an old notification after lock or transport loss.
  bool disarm() {
    final wasActionable = isActionable;
    _consumed = true;
    return wasActionable;
  }

  /// Check identity again after all asynchronous policy checks. Claim the
  /// decision synchronously so concurrent taps cannot send twice.
  bool answer(
    AcpSessionManager manager,
    AcpNotificationAction action,
    String? input,
  ) {
    if (_consumed || !buttons.answers.contains(action)) return false;
    disarm();
    final pending = manager.liveNotificationRequest(key, requestKey);
    if (pending == null ||
        !identical(pending.request, _responder?.target) ||
        acpQuestionPreview(pending)?.canReply != true) {
      return false;
    }
    switch (pending) {
      case AcpPendingPermission():
        return false;
      case AcpPendingElicitation(:final elicitation):
        if (payload.kind != AcpNotificationKind.input ||
            action != AcpNotificationAction.reply ||
            input == null ||
            input.length > acpElicitationMaxStringValueCharacters ||
            input.trim().isEmpty ||
            elicitation is! AcpFormElicitation) {
          return false;
        }
        final content = {elicitation.schema.fields.single.name: input};
        return manager.tryAnswerNotification(key, pending, content: content);
      case AcpPendingFileWrite():
        return false;
    }
  }
}
