import 'package:material_ui/material_ui.dart';

/// Asks the user to confirm a destructive delete.
///
/// Resolves like [showConfirmationDialog].
Future<bool> showDeleteConfirmationDialog(
  BuildContext context, {
  required String title,
  required String message,
  String confirmLabel = 'Delete',
  bool? requestFocus,
}) => showConfirmationDialog(
  context,
  title: title,
  message: message,
  confirmLabel: confirmLabel,
  destructive: true,
  requestFocus: requestFocus,
);

/// Asks the user to confirm an action, with a red button when it is
/// [destructive].
///
/// Resolves to `true` only when the user taps [confirmLabel]; dismissing the
/// dialog or tapping [cancelLabel] resolves to `false`.
Future<bool> showConfirmationDialog(
  BuildContext context, {
  required String title,
  required String message,
  required String confirmLabel,
  String cancelLabel = 'Cancel',
  bool destructive = false,
  bool scrollable = false,
  bool? requestFocus,
}) async {
  final confirmed = await showDialog<bool>(
    context: context,
    requestFocus: requestFocus,
    builder: (context) {
      final colorScheme = Theme.of(context).colorScheme;
      return AlertDialog(
        scrollable: scrollable,
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(cancelLabel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            style: destructive
                ? FilledButton.styleFrom(
                    backgroundColor: colorScheme.error,
                    foregroundColor: colorScheme.onError,
                  )
                : null,
            child: Text(confirmLabel),
          ),
        ],
      );
    },
  );
  return confirmed ?? false;
}
