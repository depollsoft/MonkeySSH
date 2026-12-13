import 'package:material_ui/material_ui.dart';

import '../../app/theme.dart';
import '../../domain/models/acp_session_keys.dart';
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
    this.isCurrent,
    this.onReview,
    this.onVisible,
    this.onReconnect,
    this.onAgentExit,
    this.upload,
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

  /// Runs one authorized write and consumes the item only on success.
  /// Returns whether the original browser may refresh when foregrounded.
  final Future<bool> Function(Future<void> Function() write)? upload;

  /// Releases a share when an embedded conversation is replaced in place.
  final VoidCallback? onAgentExit;

  /// Rechecks the foreground, authorization and destination after async work.
  final bool Function()? isCurrent;

  /// Registers a confirmation so the bridge can revoke it on lock or expiry.
  final Future<bool?> Function(DialogRoute<bool> dialog)? onReview;

  /// Binds the handoff to the page even when a window swap removes this bar.
  final ValueChanged<ModalRoute<Object?>>? onVisible;

  /// Follows the selected chat when its reconnect creates a new bridge.
  final void Function(AcpSessionKey from, AcpSessionKey to)? onReconnect;

  /// Presents a share review only while the initiating route is current.
  Future<bool?> confirm(
    BuildContext context,
    WidgetBuilder builder, {
    bool? requestFocus,
  }) async {
    if (isCurrent?.call() == false ||
        ModalRoute.isCurrentOf(context) == false) {
      return false;
    }
    final dialog = DialogRoute<bool>(
      context: context,
      requestFocus: requestFocus,
      builder: (context) => isCurrent?.call() == false
          ? const SizedBox.shrink()
          : builder(context),
    );
    return onReview?.call(dialog) ??
        Navigator.of(context, rootNavigator: true).push(dialog);
  }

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
  Widget build(BuildContext context) {
    final route = ModalRoute.of(context);
    if (route != null && route.isCurrent) share.onVisible?.call(route);
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final host = share.destination?.hostLabel;
    final detail = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (host != null)
          Text(
            host,
            style: FluttyTheme.monoStyle.copyWith(color: colors.onSurface),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        Text(
          message ?? share.item!.summary,
          style: theme.textTheme.bodyMedium?.copyWith(color: colors.onSurface),
          maxLines: message == null ? 2 : 4,
          overflow: TextOverflow.ellipsis,
        ),
      ],
    );
    final change = IconButton(
      tooltip: 'Change destination',
      icon: const Icon(Icons.swap_horiz),
      onPressed: share.chooseAgain,
    );
    final discard = IconButton(
      tooltip: 'Discard share',
      icon: const Icon(Icons.close),
      onPressed: share.finish,
    );
    final action = TextButton(onPressed: onPressed, child: Text(label));
    return Material(
      color: colors.surfaceContainerHigh,
      child: SafeArea(
        top: false,
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: FluttyTheme.spacingXs),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final stacked =
                  constraints.maxWidth < 360 ||
                  MediaQuery.textScalerOf(context).scale(14) > 18 ||
                  message != null;
              if (!stacked) {
                return Row(
                  children: [
                    change,
                    Expanded(child: detail),
                    action,
                    discard,
                  ],
                );
              }
              return Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      change,
                      Expanded(child: detail),
                      discard,
                    ],
                  ),
                  action,
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}
