import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../domain/services/auth_service.dart';

/// A PIN action that follows the service deadline while it is visible.
class PinRetryButton extends StatefulWidget {
  /// Shows the countdown in place of [label] while PIN checks are paused.
  const PinRetryButton({
    required this.status,
    required this.label,
    required this.onPressed,
    this.elevated = false,
    super.key,
  });

  /// Retry status from the service that will check this PIN.
  final PinRetryStatus status;

  /// Action label when available.
  final String label;

  /// Null while a check is in progress.
  final VoidCallback? onPressed;

  /// Use the lock screen's elevated button style.
  final bool elevated;

  @override
  State<PinRetryButton> createState() => _PinRetryButtonState();
}

class _PinRetryButtonState extends State<PinRetryButton>
    with WidgetsBindingObserver {
  Timer? _timer;
  bool _visible = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.status.addListener(_changed);
    _schedule();
  }

  @override
  void didUpdateWidget(PinRetryButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.status != widget.status) {
      oldWidget.status.removeListener(_changed);
      widget.status.addListener(_changed);
      _schedule();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _visible = state == AppLifecycleState.resumed;
    _changed();
  }

  void _changed() {
    _schedule();
    if (_visible) setState(() {});
  }

  void _schedule() {
    _timer?.cancel();
    if (_visible && widget.status.secondsLeft > 0) {
      _timer = Timer(const Duration(seconds: 1), _changed);
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    widget.status.removeListener(_changed);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final seconds = widget.status.secondsLeft;
    final action = seconds > 0 ? null : widget.onPressed;
    final Widget content;
    if (seconds > 0) {
      final minutes = seconds ~/ 60;
      final remaining = seconds % 60;
      final spoken = [
        if (minutes > 0) '$minutes ${minutes == 1 ? 'minute' : 'minutes'}',
        if (remaining > 0)
          '$remaining ${remaining == 1 ? 'second' : 'seconds'}',
      ].join(' ');
      content = Text(
        'Try again in $minutes:${remaining.toString().padLeft(2, '0')}',
        semanticsLabel: 'PIN unavailable. Try again in $spoken.',
      );
    } else if (action == null) {
      content = const SizedBox.square(
        dimension: 20,
        child: CircularProgressIndicator(strokeWidth: 2),
      );
    } else {
      content = Text(widget.label);
    }
    return widget.elevated
        ? ElevatedButton(onPressed: action, child: content)
        : FilledButton(onPressed: action, child: content);
  }
}
