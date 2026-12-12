import 'package:material_ui/material_ui.dart';

import '../models/incoming_share.dart';

/// One pending, in-memory handoff above the app navigator.
class IncomingShareScope extends InheritedWidget {
  /// Creates a handoff. [finish] validates that it is still current.
  const IncomingShareScope({
    required this.item,
    required this.destination,
    required this.finish,
    required this.chooseAgain,
    required super.child,
    super.key,
  });

  /// The item awaiting confirmation.
  final IncomingShare? item;

  /// The user's target.
  final ShareDestination? destination;

  /// Discards the pending item, returning false if it expired or was revoked.
  final bool Function() finish;

  /// Reopens the picker without applying anything.
  final VoidCallback chooseAgain;

  /// Watches the handoff, if present.
  static IncomingShareScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<IncomingShareScope>();

  @override
  bool updateShouldNotify(IncomingShareScope oldWidget) =>
      oldWidget.destination != destination || oldWidget.item != item;
}

/// A compact, cancellable review step at the actual destination.
class IncomingShareBar extends StatelessWidget {
  /// Creates a pending share bar.
  const IncomingShareBar({
    required this.share,
    required this.label,
    required this.onPressed,
    this.message,
    super.key,
  });

  /// Active handoff.
  final IncomingShareScope share;

  /// User action, such as adding to the draft or reviewing a paste.
  final String label;

  /// A reason the user cannot proceed yet.
  final String? message;

  /// Confirms the chosen action.
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => Material(
    color: Theme.of(context).colorScheme.secondaryContainer,
    child: SafeArea(
      top: false,
      bottom: false,
      child: Row(
        children: [
          IconButton(
            tooltip: 'Change destination',
            icon: const Icon(Icons.swap_horiz),
            onPressed: share.chooseAgain,
          ),
          Expanded(
            child: Text(
              message ?? share.item!.attachment?.name ?? share.item!.text,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          TextButton(onPressed: onPressed, child: Text(label)),
          IconButton(
            tooltip: 'Discard share',
            icon: const Icon(Icons.close),
            onPressed: share.finish,
          ),
        ],
      ),
    ),
  );
}
