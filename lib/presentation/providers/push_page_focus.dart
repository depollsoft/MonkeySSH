import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/models/host_notifications.dart';
import '../../domain/services/push/push_event.dart';

/// The connection, MonkeyMux window or native agent shown by one app page.
typedef PushPageFocus = ({
  int hostId,
  int? connectionId,
  NotificationRoute? route,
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
  bool Function(PushNavigationTarget)? _open;

  /// Gives the terminal that reported this page's focus first chance to
  /// handle a foreground notification without replacing the page.
  bool tryOpen(PushNavigationTarget target) =>
      _latest?.hostId == target.hostId &&
      target.canViewOn(_latest?.connectionId, liveRoute: _latest?.route) &&
      (_open?.call(target) ?? false);

  /// A build can be followed by a newer window snapshot in the same frame.
  void report(
    PushPageFocus focus, {
    bool Function(PushNavigationTarget)? onOpen,
  }) {
    _open = onOpen;
    if (_latest == focus) return;
    _latest = focus;
    scheduleMicrotask(() {
      if (ref.mounted && _latest == focus && state != focus) state = focus;
    });
  }
}
