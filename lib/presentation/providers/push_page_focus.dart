import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// The connection, MonkeyMux window or native agent shown by one app page.
typedef PushPageFocus = ({
  int hostId,
  int? connectionId,
  String? sessionName,
  String? windowId,
  String? bridgeId,
  String? acpSessionId,
});

/// Each page keeps its own focus while another terminal is stacked above it.
final pushPageFocusProvider = NotifierProvider.autoDispose
    .family<PushPageFocusNotifier, PushPageFocus?, LocalKey>(
      (_) => PushPageFocusNotifier(),
    );

/// Publishes changes from page builds and MonkeyMux window snapshots.
class PushPageFocusNotifier extends Notifier<PushPageFocus?> {
  @override
  PushPageFocus? build() => null;

  PushPageFocus? _latest;

  /// A build can be followed by a newer window snapshot in the same frame.
  void report(PushPageFocus focus) {
    if (_latest == focus) return;
    _latest = focus;
    scheduleMicrotask(() {
      if (ref.mounted && _latest == focus && state != focus) state = focus;
    });
  }
}
