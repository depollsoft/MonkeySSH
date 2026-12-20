import 'dart:async';

import 'package:material_ui/material_ui.dart';

/// Optional work to cancel synchronously when a share loses authorization.
typedef ShareRouteRegistration = bool Function(
  ModalRoute<Object?> route, {
  VoidCallback? onRevoke,
});

/// Only the automatic reopen of the selected chat belongs to a handoff.
/// Manual reconnects and other chats on the same socket have no such owner.
typedef ShareReconnect = ({
  bool Function() isCurrent,
  ShareRouteRegistration register,
});

/// A launch started by a share owns only the routes it registered.
/// Ordinary session launches use the normal app navigation helpers.
class AcpLaunchScope extends InheritedWidget {
  /// Carries a revocable route registration into nested launch prompts.
  const AcpLaunchScope({
    required this.register,
    required super.child,
    super.key,
  });

  /// Returns false once the launch has expired or lost authorization.
  final ShareRouteRegistration register;

  /// Looks up the initiating share, if any, without watching unrelated routes.
  static ShareRouteRegistration? maybeOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<AcpLaunchScope>()?.register;

  /// Completes a delayed result without popping an intervening picker.
  static void complete<T>(BuildContext context, T result) {
    final route = ModalRoute.of(context);
    if (route == null || route.isCurrent) {
      Navigator.of(context).pop(result);
    } else if (route.isActive) {
      Navigator.of(context).removeRoute(route, result);
    }
  }

  @override
  bool updateShouldNotify(AcpLaunchScope oldWidget) =>
      oldWidget.register != register;
}

/// Registers a nested launch prompt before it can outlive a share.
Future<T?> showAcpLaunchDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  ShareRouteRegistration? registerShareRoute,
}) {
  final register = registerShareRoute ?? AcpLaunchScope.maybeOf(context);
  if (register == null) {
    return showDialog<T>(context: context, builder: builder);
  }
  final navigator = Navigator.of(context, rootNavigator: true);
  final dialog = DialogRoute<T>(
    context: context,
    themes: InheritedTheme.capture(from: context, to: navigator.context),
    builder: (context) => AcpLaunchScope(
      register: register,
      child: Builder(builder: builder),
    ),
  );
  if (!register(dialog)) return Future<T?>.value();
  return navigator.push(dialog);
}

/// Presents the session form or a launch choice. A revocable owner must
/// know the exact route before its first frame, even under another dialog.
Future<T?> showAcpLaunchSheet<T>(
  BuildContext context, {
  required WidgetBuilder builder,
  ShareRouteRegistration? register,
  VoidCallback? onRevoke,
  Future<void>? cancellation,
}) {
  final owner = register ?? AcpLaunchScope.maybeOf(context);
  if (owner == null && cancellation == null) {
    return showModalBottomSheet<T>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: builder,
    );
  }
  final navigator = Navigator.of(context);
  final labels = MaterialLocalizations.of(context);
  final route = ModalBottomSheetRoute<T>(
    capturedThemes: InheritedTheme.capture(
      from: context,
      to: navigator.context,
    ),
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    barrierLabel: labels.scrimLabel,
    barrierOnTapHint: labels.scrimOnTapHint(labels.bottomSheetLabel),
    modalBarrierColor: Theme.of(context).bottomSheetTheme.modalBarrierColor,
    builder: owner == null
        ? builder
        : (context) => AcpLaunchScope(
            register: owner,
            child: Builder(builder: builder),
          ),
  );
  if (owner?.call(route, onRevoke: onRevoke) == false) {
    return Future<T?>.value();
  }
  if (cancellation != null) {
    unawaited(
      cancellation.then((_) {
        if (navigator.mounted && route.isActive) navigator.removeRoute(route);
      }),
    );
  }
  return navigator.push(route);
}
