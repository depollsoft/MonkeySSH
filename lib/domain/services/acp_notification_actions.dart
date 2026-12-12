import 'package:clock/clock.dart';

import '../models/acp_client_capabilities.dart';
import '../models/acp_elicitation.dart';
import '../models/acp_json.dart';
import '../models/acp_permission_policy.dart';
import '../models/acp_session_keys.dart';
import '../models/acp_updates.dart';
import 'acp_json_rpc_connection.dart';
import 'acp_notification_buttons.dart';
import 'acp_session_manager.dart';
import 'local_notification_service.dart';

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
  }) : _responder = pending == null ? null : WeakReference(pending.request),
       buttons = _buttons(pending);

  /// Session, window, kind and one-off reference posted to the OS.
  final AcpNotificationPayload payload;

  /// Exact chat that displayed the request.
  final AcpSessionKey key;

  /// Local registry decision key, never the reusable wire id.
  final String requestKey;

  /// Stable key used by the chat's existing scroll-to-request affordance.
  final String cardKey;

  /// Buttons offered at posting time.
  final AcpNotificationButtons buttons;
  final WeakReference<AcpJsonRpcServerRequest>? _responder;
  bool _consumed = false;

  /// Permanently disarm an old notification after lock or transport loss.
  void disarm() => _consumed = true;

  /// Check identity again after all asynchronous policy checks. Claim the
  /// decision before the first await so concurrent taps cannot send twice.
  Future<bool> answer(
    AcpSessionManager manager,
    AcpNotificationAction action,
    String? input,
  ) async {
    if (_consumed || !buttons.answers.contains(action)) return false;
    disarm();
    final pending = manager.liveNotificationRequest(key, requestKey);
    if (pending == null ||
        !identical(pending.request, _responder?.target) ||
        _buttons(pending) != buttons) {
      return false;
    }
    switch (pending) {
      case AcpPendingPermission(:final permission):
        if (payload.kind != AcpNotificationKind.permission) return false;
        final option = _option(permission, action);
        if (option == null) return false;
        await manager.respondToPermission(key, requestKey, option.id);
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
        if (elicitation.validateContent(content).isNotEmpty) return false;
        await manager.acceptElicitation(key, requestKey, content: content);
      case AcpPendingFileWrite():
        return false;
    }
    return true;
  }

  static AcpNotificationButtons _buttons(AcpPendingClientRequest? pending) {
    if (pending == null) return AcpNotificationButtons.review;
    final age = clock.now().difference(pending.requestedAt);
    if (age.isNegative || age > const Duration(minutes: 10)) {
      return AcpNotificationButtons.review;
    }
    final params = AcpJson.object(pending.request.params);
    switch (pending) {
      case AcpPendingPermission(:final permission):
        // Missing kinds default to reject_once in the permissive UI parser.
        // A button must have an explicit, unambiguous wire meaning.
        final raw = params?['options'];
        if (isAcpInteractionToolCallId(permission.toolCall.toolCallId) ||
            permission.toolCall.toolKind == AcpToolKind.switchMode ||
            permission.subject is AcpOtherPermissionSubject ||
            raw is! List ||
            raw.length != permission.options.length ||
            raw.any((option) => option is! Map || option['kind'] is! String) ||
            permission.options.any(
              (option) =>
                  option.id.trim().isEmpty || option.securityWarning != null,
            ) ||
            permission.options.map((o) => o.id).toSet().length != raw.length) {
          return AcpNotificationButtons.review;
        }
        return switch ((
          _option(permission, AcpNotificationAction.allow) != null,
          _option(permission, AcpNotificationAction.deny) != null,
        )) {
          (true, true) => AcpNotificationButtons.permission,
          (true, false) => AcpNotificationButtons.allow,
          (false, true) => AcpNotificationButtons.deny,
          _ => AcpNotificationButtons.review,
        };
      case AcpPendingElicitation(:final elicitation):
        // Only a plain single-field form. Check the wire schema too: the UI
        // tolerates unknown formats and patterns it cannot compile.
        if (elicitation is! AcpFormElicitation ||
            elicitation.schema.fields.length != 1) {
          return AcpNotificationButtons.review;
        }
        final field = elicitation.schema.fields.single;
        final schema = AcpJson.object(params?['requestedSchema']);
        final requiredNames = schema?['required'];
        final properties = AcpJson.object(schema?['properties']);
        final raw = AcpJson.object(properties?[field.name]);
        if (field is! AcpStringElicitationField ||
            schema?['type'] != 'object' ||
            requiredNames is! List ||
            requiredNames.length != 1 ||
            !field.isRequired ||
            field.companionOf != null ||
            field.options != null ||
            raw == null ||
            raw.keys.any(
              (key) => !const {
                'type',
                'title',
                'description',
                'minLength',
                'maxLength',
              }.contains(key),
            )) {
          return AcpNotificationButtons.review;
        }
        return AcpNotificationButtons.input;
      case AcpPendingFileWrite():
        return AcpNotificationButtons.review;
    }
  }

  static AcpPermissionOption? _option(
    AcpPermissionRequest permission,
    AcpNotificationAction action,
  ) {
    final kind = switch (action) {
      AcpNotificationAction.allow => AcpPermissionOptionKind.allowOnce,
      AcpNotificationAction.deny => AcpPermissionOptionKind.rejectOnce,
      _ => null,
    };
    return permission.options
        .where((option) => option.kind == kind)
        .singleOrNull;
  }
}
