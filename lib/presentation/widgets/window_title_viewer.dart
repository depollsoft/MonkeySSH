import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/services/ssh_service.dart';

/// Keeps the titles of a workspace's windows current while [child] shows them.
///
/// Wrap every list of windows in one ([windowTitleViewersProvider]). It counts
/// only while its tickers run, so not behind an opaque page.
class WindowTitleViewer extends ConsumerStatefulWidget {
  /// Creates a [WindowTitleViewer].
  const WindowTitleViewer({
    required this.connectionId,
    required this.child,
    this.visible = true,
    super.key,
  });

  /// The connection whose windows [child] shows.
  final int connectionId;

  /// Whether [child] shows them now.
  final bool visible;

  /// The list of windows.
  final Widget child;

  @override
  ConsumerState<WindowTitleViewer> createState() => _WindowTitleViewerState();
}

class _WindowTitleViewerState extends ConsumerState<WindowTitleViewer> {
  int? _counted;
  VoidCallback? _release;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(WindowTitleViewer oldWidget) {
    super.didUpdateWidget(oldWidget);
    _sync();
  }

  @override
  void dispose() {
    _release?.call();
    super.dispose();
  }

  void _sync() {
    final shown = widget.visible && TickerMode.valuesOf(context).enabled
        ? widget.connectionId
        : null;
    if (shown == _counted) return;
    _counted = shown;
    _release?.call();
    _release = shown == null
        ? null
        : ref.read(windowTitleViewersProvider).add(shown);
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
