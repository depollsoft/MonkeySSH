import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/router.dart';
import '../../domain/models/acp_session_keys.dart';
import '../../domain/services/acp_session_manager.dart';

/// The native chats currently on screen, by session key.
///
/// A chat opens while its agent is still being set up, from whichever
/// screen started it. When that setup fails, the open chat shows why, and
/// the screen that started it tells the user only when no chat does.
class AcpOpenChats {
  final Map<String, int> _counts = <String, int>{};

  /// Records a chat showing [key].
  void add(AcpSessionKey key) =>
      _counts.update(key.value, (count) => count + 1, ifAbsent: () => 1);

  /// Records that a chat no longer shows [key].
  void remove(AcpSessionKey key) {
    final count = _counts[key.value];
    if (count == null) return;
    if (count <= 1) {
      _counts.remove(key.value);
    } else {
      _counts[key.value] = count - 1;
    }
  }

  /// Whether a chat shows [key].
  bool contains(AcpSessionKey key) => _counts.containsKey(key.value);
}

/// The app's open native chats.
final acpOpenChatsProvider = Provider<AcpOpenChats>((ref) => AcpOpenChats());

/// Tells the user that the session under [key], whose chat already opened,
/// could not be set up, unless a chat for it is on screen and says so.
///
/// [show] opens that chat, which explains the failure and can try again.
void notifyNativeAcpSetupFailed({
  required AcpOpenChats openChats,
  required AcpSessionManager manager,
  required AcpSessionKey key,
  required VoidCallback show,
}) {
  if (openChats.contains(key)) return;
  final failure = manager.setupFailure(key);
  if (failure == null) return;
  final context = appNavigatorKey.currentContext;
  if (context == null || !context.mounted) return;
  ScaffoldMessenger.maybeOf(context)?.showSnackBar(
    SnackBar(
      content: Text('${failure.providerLabel} couldn’t start.'),
      action: SnackBarAction(label: 'Show', onPressed: show),
    ),
  );
}
