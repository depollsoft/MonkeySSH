import 'package:clock/clock.dart';

import '../models/acp_client_capabilities.dart';
import '../models/acp_elicitation.dart';
import '../models/acp_json.dart';
import '../models/acp_session_keys.dart';
import '../models/acp_updates.dart';
import 'acp_json_rpc_connection.dart';
import 'acp_notification_buttons.dart';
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

/// One local notification's link to a card. Only a random reference to this
/// object goes in the payload. Neither a cold start nor a remote push can
/// reconstruct an answer from a provider's reusable JSON-RPC id.
final class AcpNotificationDecision {
  /// Captures the live responder without keeping the request content alive.
  AcpNotificationDecision({
    required this.payload,
    required this.key,
    required this.requestKey,
    required this.cardKey,
    required AcpPendingClientRequest? pending,
    required this.options,
    required this.revision,
  }) : _responder = pending == null ? null : WeakReference(pending.request),
       _eligible = options.previews && _eligibleQuestion(pending),
       _selfContained =
           pending is AcpPendingElicitation &&
           _replySubject.hasMatch(pending.elicitation.message);

  // A harmless preview can still be too vague for an answer outside the chat.
  static final _replySubject = RegExp(
    r'\b(branch|color|colour|theme|project|feature|page|button|style|language|framework|library|approach|version|format|title|design|layout|size|test|tests|section|heading|release|milestone|task|priority|platform|component|module|package|summary|documentation|interface|screen|font|spacing|icon|draft|build)\b',
  );
  final bool _selfContained;

  /// Only the device choice and identity are retained, never the question.
  final AgentAlertOptions options;

  /// Mutation generation at posting, checked again after device unlock.
  final int revision;
  final bool _eligible;

  /// Read the exact pending question only while building the notification.
  String? preview(AcpSessionManager manager) {
    if (!_eligible || _consumed) return null;
    final pending = manager.liveNotificationRequest(key, requestKey);
    if (pending is! AcpPendingElicitation ||
        !identical(pending.request, _responder?.target) ||
        !_eligibleQuestion(pending)) {
      return null;
    }
    return pending.elicitation.message;
  }

  /// Session, window, kind and one-off reference posted to the OS.
  final AcpNotificationPayload payload;

  /// Exact chat that displayed the request.
  final AcpSessionKey key;

  /// Local registry decision key, never the reusable wire id.
  final String requestKey;

  /// Stable key used by the chat's existing scroll-to-request affordance.
  final String cardKey;

  /// Buttons offered at posting time.
  AcpNotificationButtons get buttons =>
      _eligible && options.quickReply && !_consumed && _selfContained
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
        !_eligibleQuestion(pending)) {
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

  static bool _eligibleQuestion(AcpPendingClientRequest? pending) {
    if (pending is! AcpPendingElicitation || pending.isRequestScoped) {
      return false;
    }
    final age = clock.now().difference(pending.requestedAt);
    if (age.isNegative || age > const Duration(minutes: 5)) return false;
    final params = AcpJson.object(pending.request.params);
    final elicitation = pending.elicitation;
    if (params == null ||
        params.keys.any(
          (k) => !const {
            'sessionId',
            'mode',
            'message',
            'requestedSchema',
          }.contains(k),
        ) ||
        elicitation is! AcpFormElicitation ||
        !isPlainAgentQuestion(elicitation.message) ||
        !elicitation.canSubmit ||
        elicitation.schema.fields.length != 1) {
      return false;
    }
    final field = elicitation.schema.fields.single;
    final schema = AcpJson.object(params['requestedSchema']);
    final requiredNames = schema?['required'];
    final properties = AcpJson.object(schema?['properties']);
    final raw = AcpJson.object(properties?[field.name]);
    if (field is! AcpStringElicitationField ||
        !const {
          'answer',
          'response',
          'note',
          'text',
          'name',
        }.contains(field.name) ||
        schema == null ||
        schema['type'] != 'object' ||
        schema.keys.any(
          (key) => !const {
            'type',
            'properties',
            'required',
            'additionalProperties',
          }.contains(key),
        ) ||
        (schema.containsKey('additionalProperties') &&
            schema['additionalProperties'] != false) ||
        requiredNames is! List ||
        requiredNames.length != 1 ||
        requiredNames.single != field.name ||
        properties?.length != 1 ||
        !field.isRequired ||
        field.companionOf != null ||
        field.options != null ||
        raw == null ||
        !_validBound(raw, 'minLength', field.minLength) ||
        !_validBound(raw, 'maxLength', field.maxLength) ||
        (field.minLength ?? 0) > field.inputLimit ||
        field.inputLimit < 1 ||
        raw.keys.any(
          (key) => !const {'type', 'minLength', 'maxLength'}.contains(key),
        )) {
      return false;
    }
    return true;
  }

  static bool _validBound(AcpJsonMap raw, String key, int? parsed) =>
      !raw.containsKey(key) ||
      (raw[key] is int && parsed != null && parsed >= 0 && raw[key] == parsed);
}
