import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/router.dart';
import '../../domain/models/acp_session_keys.dart';
import '../../domain/services/acp_session_manager.dart';

/// The native chats currently on screen, by session key.
///
/// A chat opens while its agent is still being set up, from whichever
/// screen started it. When that setup fails, a chat on screen shows why, and
/// the screen that started it tells the user only when none does.
class AcpOpenChats {
  final Map<String, List<bool Function()>> _chats =
      <String, List<bool Function()>>{};

  /// Records a chat showing [key] while [visible] says it is on screen.
  void add(AcpSessionKey key, bool Function() visible) =>
      _chats.putIfAbsent(key.value, () => <bool Function()>[]).add(visible);

  /// Records that the chat registered with [visible] no longer shows [key].
  void remove(AcpSessionKey key, bool Function() visible) {
    final chats = _chats[key.value];
    if (chats == null) return;
    chats.remove(visible);
    if (chats.isEmpty) _chats.remove(key.value);
  }

  /// Whether a chat for [key] is on screen.
  bool contains(AcpSessionKey key) =>
      _chats[key.value]?.any((visible) => visible()) ?? false;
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
