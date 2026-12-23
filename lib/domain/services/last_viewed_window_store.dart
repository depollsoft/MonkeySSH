import 'dart:convert';

import 'package:collection/collection.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/acp_session_keys.dart';
import '../models/tmux_state.dart';
import 'diagnostics_log_service.dart';
import 'serial_task_queue.dart';
import 'settings_service.dart';

/// The MonkeyMux window this device showed last in a workspace.
///
/// The server only knows which terminal window its clients share. Which native
/// chat a device shows is that device's own choice, so it has to remember it.
sealed class LastViewedWindow {
  const LastViewedWindow();

  static LastViewedWindow? _fromJson(Object? json) => switch (json) {
    {'window': final String id} => LastViewedTerminal(id),
    {
      'provider': final String provider,
      'bridge': final String bridge,
      'session': final String session,
    } =>
      LastViewedChat(
        providerId: provider,
        bridgeId: bridge,
        acpSessionId: session,
      ),
    _ => null,
  };

  Map<String, String> _toJson();

  /// This window in [windows], or null once it has closed.
  TmuxWindow? findIn(Iterable<TmuxWindow> windows);
}

/// A terminal window, by its MonkeyMux window id.
final class LastViewedTerminal extends LastViewedWindow {
  /// Creates a reference to the terminal window [windowId].
  const LastViewedTerminal(this.windowId);

  /// MonkeyMux window id, such as `@3`.
  final String windowId;

  @override
  Map<String, String> _toJson() => {'window': windowId};

  @override
  TmuxWindow? findIn(Iterable<TmuxWindow> windows) => windows.firstWhereOrNull(
    (window) => !window.isNativeAcp && window.id == windowId,
  );
}

/// A native chat, by the conversation it showed.
final class LastViewedChat extends LastViewedWindow {
  /// Creates a reference to one conversation of a native chat window.
  const LastViewedChat({
    required this.providerId,
    required this.bridgeId,
    required this.acpSessionId,
  });

  /// Creates a reference to the conversation [key].
  LastViewedChat.of(AcpSessionKey key)
    : this(
        providerId: key.providerId,
        bridgeId: key.bridgeId,
        acpSessionId: key.acpSessionId,
      );

  /// Agent that ran the chat.
  final String providerId;

  /// Bridge that carried the chat.
  final String bridgeId;

  /// Conversation shown. Forks share one bridge, so the bridge alone does not
  /// name it.
  final String acpSessionId;

  @override
  Map<String, String> _toJson() => {
    'provider': providerId,
    'bridge': bridgeId,
    'session': acpSessionId,
  };

  @override
  TmuxWindow? findIn(Iterable<TmuxWindow> windows) {
    final candidates = windows.where(
      (window) => window.nativeAcpProviderId == providerId,
    );
    return candidates.firstWhereOrNull(
          (window) => window.nativeAcpBridgeId == bridgeId,
        ) ??
        // A restarted window has a new bridge, and it can hold a different
        // conversation than the one shown here.
        candidates.firstWhereOrNull(
          (window) =>
              window.nativeAcpPreviousBridgeIds.contains(bridgeId) &&
              window.nativeAcpSessionId == acpSessionId,
        );
  }
}

/// Keeps the [LastViewedWindow] of every host's workspaces on this device.
class LastViewedWindowStore {
  /// Creates a store backed by the app settings.
  LastViewedWindowStore(this._settings);

  final SettingsService _settings;
  final _writes = SerialTaskQueue();
  final _saved = <String, String>{};
  final _standIns = <String, String>{};

  static const _prefix = SettingKeys.lastViewedWindowPrefix;

  /// Loads the last viewed window of each of [hostId]'s workspaces.
  ///
  /// Never throws: a connection must open without this preference.
  Future<Map<String, LastViewedWindow>> load(int hostId) async {
    try {
      await _writes.pending;
      final rows = await _settings.getStringsWithPrefix('$_prefix[$hostId,');
      final result = <String, LastViewedWindow>{};
      for (final MapEntry(:key, :value) in rows.entries) {
        try {
          final window = LastViewedWindow._fromJson(jsonDecode(value));
          if (jsonDecode(key.substring(_prefix.length))
              case [int _, final String workspace] when window != null) {
            result[workspace] = window;
          }
        } on FormatException {
          continue;
        }
      }
      return result;
    } on Object catch (error) {
      DiagnosticsLogService.instance.warning(
        'terminal',
        'last_viewed_window_load_failed',
        fields: {'hostId': hostId, 'errorType': error.runtimeType},
      );
      return const {};
    }
  }

  /// Remembers [window] for [workspace], unless it already is.
  ///
  /// A [standIn] opened by itself because the remembered window could not be.
  /// It is not remembered, on this connection or a later one, until the user
  /// has chosen a different window in between.
  void save(
    int hostId,
    String workspace,
    LastViewedWindow window, {
    bool standIn = false,
  }) {
    final key = '$_prefix${jsonEncode([hostId, workspace])}';
    final value = jsonEncode(window._toJson());
    if (standIn) _standIns[key] = value;
    if (_standIns[key] == value) return;
    _standIns.remove(key);
    if (_saved[key] == value) return;
    _saved[key] = value;
    _writes
        .run(
          () => _settings.setString(key, value),
          onError: (_, _) {
            // Let the next save of this window try again.
            if (_saved[key] == value) _saved.remove(key);
          },
        )
        .ignore();
  }
}

/// Provider for [LastViewedWindowStore].
final lastViewedWindowStoreProvider = Provider<LastViewedWindowStore>((ref) {
  ref.watch(settingsGenerationProvider);
  return LastViewedWindowStore(ref.watch(settingsServiceProvider));
});
