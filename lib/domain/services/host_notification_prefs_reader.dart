import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/repositories/host_repository.dart';
import '../models/host_notifications.dart';
import 'push/push_event.dart';

/// Reads a saved host's notification preferences at the moment a
/// notification is about to show. A host that is gone allows everything, as
/// before per-host preferences existed. A failed read falls back to the
/// host's last good read, so a passing database error does not turn back on
/// what the user turned off; with no earlier read it allows everything,
/// rather than hiding an approval.
final hostNotificationPrefsReaderProvider =
    Provider<Future<HostNotificationPrefs> Function(int hostId)>((ref) {
      final repository = ref.watch(hostRepositoryProvider);
      final lastRead = <int, HostNotificationPrefs>{};
      return (hostId) async {
        try {
          final prefs = await repository.getNotificationPrefs(hostId);
          if (prefs == null) {
            lastRead.remove(hostId);
            return const HostNotificationPrefs();
          }
          return lastRead[hostId] = prefs;
        } on Object {
          return lastRead[hostId] ?? const HostNotificationPrefs();
        }
      };
    });

/// A saved host's notification preferences as they change, for code that
/// must decide synchronously, such as the window bar keeping its alerts in
/// order with their close requests. A host that is gone allows everything.
final hostNotificationPrefsProvider = StreamProvider.autoDispose
    .family<HostNotificationPrefs, int>((ref, hostId) {
      final repository = ref.watch(hostRepositoryProvider);
      return repository.watchNotificationPrefs(hostId);
    });

/// Whether a host's preferences allow a push of [kind]. An `alert` from a
/// helper that names its [alertCategories] shows when any of them is on;
/// one from an older helper, which does not say, shows only while both
/// window alerts and shell notifications are on. A test is always allowed.
bool pushKindAllowedByHost(
  PushEventKind kind,
  HostNotificationPrefs prefs, {
  Set<String>? alertCategories,
  DateTime? now,
}) => switch (kind) {
  PushEventKind.test || PushEventKind.clear => true,
  _ when !prefs.pushWhenClosed || prefs.isMuted(now: now) => false,
  PushEventKind.permission || PushEventKind.input => prefs.agentAttention,
  PushEventKind.finished => prefs.agentFinished,
  PushEventKind.alert => switch (alertCategories) {
    final Set<String> categories when categories.isNotEmpty =>
      (categories.contains('bell') && prefs.windowAlerts) ||
          (categories.contains('notice') && prefs.shellNotifications),
    _ => prefs.windowAlerts && prefs.shellNotifications,
  },
};
