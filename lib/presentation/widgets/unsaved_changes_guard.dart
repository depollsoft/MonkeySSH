import 'dart:async';

import 'package:go_router/go_router.dart';

import 'package:material_ui/material_ui.dart';

/// Blocks route pops while a page has unsaved changes.
class UnsavedChangesGuard extends StatefulWidget {
  /// Creates a guard that asks for confirmation before discarding changes.
  const UnsavedChangesGuard({
    required this.hasUnsavedChanges,
    required this.child,
    this.title = 'Discard changes?',
    this.message = 'You have unsaved changes. If you leave now, those changes will be lost.',
    super.key,
  });

  /// Whether leaving the current route would discard unsaved user changes.
  final bool hasUnsavedChanges;

  /// The guarded page content.
  final Widget child;

  /// Dialog title shown when the user tries to leave.
  final String title;

  /// Dialog body shown when the user tries to leave.
  final String message;

  @override
  State<UnsavedChangesGuard> createState() => _UnsavedChangesGuardState();
}

class _UnsavedChangesGuardState extends State<UnsavedChangesGuard> {
  bool _allowNextPop = false;
  bool _isShowingPrompt = false;

  bool get _canPop => _allowNextPop || !widget.hasUnsavedChanges;

  @override
  void didUpdateWidget(covariant UnsavedChangesGuard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.hasUnsavedChanges && _allowNextPop) {
      _allowNextPop = false;
    }
  }

  @override
  Widget build(BuildContext context) => PopScope<Object?>(
    canPop: _canPop,
    onPopInvokedWithResult: (didPop, result) {
      if (didPop || _canPop || _isShowingPrompt) {
        return;
      }
      unawaited(_confirmDiscardAndPop(result));
    },
    child: widget.child,
  );

  // Keep a pending navigation result (such as the next file on a tablet)
  // only if the user explicitly discards the draft.
  Future<void> _confirmDiscardAndPop(Object? result) async {
    _isShowingPrompt = true;
    final shouldDiscard = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(widget.title),
        content: Text(widget.message),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('Keep editing'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(dialogContext).colorScheme.error,
              foregroundColor: Theme.of(dialogContext).colorScheme.onError,
            ),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('Discard'),
          ),
        ],
      ),
    );
    _isShowingPrompt = false;

    if (!mounted || shouldDiscard != true) {
      return;
    }

    setState(() => _allowNextPop = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) {
        return;
      }
      unawaited(_popGuardedRoute(result));
    });
  }

  Future<void> _popGuardedRoute(Object? result) async {
    final navigator = Navigator.of(context);
    if (navigator.canPop()) {
      navigator.pop(result);
      return;
    }
    final router = GoRouter.maybeOf(context);
    if (router != null && router.canPop()) {
      router.pop(result);
      return;
    }
    await navigator.maybePop(result);
  }
}

/// Pops the current route on the next frame (after any pending dirty-state
/// reset clears [UnsavedChangesGuard]) and displays [snackBar].
void schedulePopWithSnackBar(BuildContext context, SnackBar snackBar) {
  final messenger = ScaffoldMessenger.of(context);
  WidgetsBinding.instance.addPostFrameCallback((_) {
    if (!context.mounted) {
      return;
    }
    context.pop();
    messenger.showSnackBar(snackBar);
  });
}
