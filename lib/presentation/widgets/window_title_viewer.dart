import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/services/ssh_service.dart';
import 'connection_viewer.dart';

/// Keeps the titles of a workspace's windows current while [child] shows them.
///
/// Wrap every list of windows in one ([windowTitleViewersProvider]). It counts
/// only while its tickers run, so not behind an opaque page.
class WindowTitleViewer extends ConnectionViewer {
  /// Creates a [WindowTitleViewer].
  const WindowTitleViewer({
    required this.connectionId,
    required super.child,
    super.visible,
    super.key,
  });

  /// The connection whose windows [child] shows.
  final int connectionId;

  @override
  Iterable<int> get connectionIds => [connectionId];

  @override
  Provider<ConnectionViewers> get viewers => windowTitleViewersProvider;
}
