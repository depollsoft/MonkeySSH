import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/services/ssh_service.dart';

/// Counts connections in a [ConnectionViewers] while [child] shows something
/// about them.
///
/// It counts only while its tickers run, so not behind an opaque page. The
/// widget owns the count, not a provider that reads what it shows: Riverpod
/// lets go of a provider's dependencies each time the provider is rebuilt, so
/// every update would leave and come back.
abstract class ConnectionViewer extends ConsumerStatefulWidget {
  /// Creates a [ConnectionViewer].
  const ConnectionViewer({required this.child, this.visible = true, super.key});

  /// Where the connections are counted.
  Provider<ConnectionViewers> get viewers;

  /// The connections [child] shows.
  Iterable<int> get connectionIds;

  /// Whether [child] shows them now.
  final bool visible;

  /// The widget that shows the connections.
  final Widget child;

  @override
  ConsumerState<ConnectionViewer> createState() => _ConnectionViewerState();
}

class _ConnectionViewerState extends ConsumerState<ConnectionViewer> {
  var _releases = <int, VoidCallback>{};

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(ConnectionViewer oldWidget) {
    super.didUpdateWidget(oldWidget);
    _sync();
  }

  @override
  void dispose() {
    for (final release in _releases.values) {
      release();
    }
    super.dispose();
  }

  void _sync() {
    final shown = widget.visible && TickerMode.valuesOf(context).enabled
        ? widget.connectionIds.toSet()
        : const <int>{};
    if (setEquals(shown, _releases.keys.toSet())) return;
    final viewers = ref.read(widget.viewers);
    final previous = _releases;
    _releases = {
      for (final id in shown) id: previous.remove(id) ?? viewers.add(id),
    };
    for (final release in previous.values) {
      release();
    }
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// Keeps the previews of connections live while [child] shows them.
///
/// Wrap every widget that shows a preview in one
/// ([previewedConnectionsProvider]), also while there is no preview yet: the
/// first one is only made once somebody looks.
class ConnectionPreviewViewer extends ConnectionViewer {
  /// Creates a [ConnectionPreviewViewer].
  const ConnectionPreviewViewer({
    required this.connectionIds,
    required super.child,
    super.visible,
    super.key,
  });

  @override
  final List<int> connectionIds;

  @override
  Provider<ConnectionViewers> get viewers => previewedConnectionsProvider;
}
