import 'package:flutter_local_notifications/flutter_local_notifications.dart';

/// Only these fixed identifiers and labels cross the platform boundary.
/// The provider's options, their labels and the question stay in memory.
enum AcpNotificationAction {
  /// Submit a single text field.
  reply('acp.reply', 'Reply'),

  /// Navigate through app authentication.
  open('acp.open', 'Review request');

  const AcpNotificationAction(this.id, this.label);

  /// Platform action identifier.
  final String id;

  /// Fixed app label, never supplied by a provider.
  final String label;

  /// Unknown actions can only open the app.
  static AcpNotificationAction fromId(String? id) =>
      values.where((action) => action.id == id).firstOrNull ?? open;
}

/// The subsets a request may actually support. iOS registers them up front.
enum AcpNotificationButtons {
  /// Open the request for review.
  review([]),

  /// One free-text answer.
  input([AcpNotificationAction.reply]);

  const AcpNotificationButtons(this.answers);

  /// Supported answers. Open is always added separately.
  final List<AcpNotificationAction> answers;

  /// Registered iOS notification category.
  String get category => 'acp.$name';

  /// Foreground delivery reaches the engine that owns the live attachment.
  /// A cold start or a lost attachment can then open the chat instead.
  static final categories = [
    for (final buttons in values)
      DarwinNotificationCategory(
        buttons.category,
        actions: [
          for (final action in [AcpNotificationAction.open, ...buttons.answers])
            if (action == AcpNotificationAction.reply)
              DarwinNotificationAction.text(
                action.id,
                action.label,
                buttonTitle: 'Send',
                placeholder: 'Reply',
                options: _options,
              )
            else
              DarwinNotificationAction.plain(
                action.id,
                action.label,
                options: _options,
              ),
        ],
      ),
  ];

  static const _options = {
    DarwinNotificationActionOption.authenticationRequired,
    DarwinNotificationActionOption.foreground,
  };
}
