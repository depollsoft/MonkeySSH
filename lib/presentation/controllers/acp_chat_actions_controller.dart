/// Lets a containing shell trigger native chat actions that the embedded
/// conversation has no app bar of its own to offer.
library;

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

/// Compact summary of live native-chat work shown inside the bottom mux bar.
@immutable
final class AcpChatActivityChip {
  /// Creates an activity chip descriptor.
  const AcpChatActivityChip({
    required this.label,
    required this.icon,
    required this.needsInput,
    required this.onTap,
  });

  /// Short status summary such as `1 queued` or `2 running`.
  final String label;

  /// Semantic icon matching the ongoing-activity header.
  final IconData icon;

  /// Whether at least one activity is waiting on the user.
  final bool needsInput;

  /// Opens the full ongoing-activity sheet for the active native chat.
  final VoidCallback onTap;

  /// Whether [other] displays the same icon, label, and urgency.
  bool matchesDisplay(AcpChatActivityChip? other) =>
      other != null &&
      other.label == label &&
      other.icon == icon &&
      other.needsInput == needsInput;
}

/// Forwards transcript and session actions to the currently mounted native chat.
///
/// The terminal shell owns one of these and passes it to its embedded
/// conversation; its overflow menu calls these hooks when a native agent window
/// is active. Calls are ignored while no conversation is attached.
class AcpChatActionsController {
  Object? _owner;
  Object? _chipOwner;
  VoidCallback? _openSearch;
  VoidCallback? _exportTranscript;
  VoidCallback? _resumeSession;
  VoidCallback? _openSettings;
  VoidCallback? _openModelProviders;
  VoidCallback? _reconnect;
  VoidCallback? _renameSession;
  VoidCallback? _forkSession;
  VoidCallback? _signOut;
  final ValueNotifier<AcpChatActivityChip?> _activityChip =
      ValueNotifier<AcpChatActivityChip?>(null);
  bool _disposed = false;

  /// Whether a conversation is attached to receive actions.
  bool get isAttached => _owner != null;

  /// Current ongoing-activity summary published by the active native chat.
  ValueListenable<AcpChatActivityChip?> get activityChip => _activityChip;

  /// Publishes [chip] for the currently attached native chat [owner].
  void updateActivityChip(Object owner, AcpChatActivityChip? chip) {
    if (_disposed || !identical(_owner, owner)) return;
    _chipOwner = chip == null ? null : owner;
    final current = _activityChip.value;
    if (chip == null && current == null) return;
    if (chip != null &&
        chip.matchesDisplay(current) &&
        chip.onTap == current?.onTap) {
      return;
    }
    _activityChip.value = chip;
  }

  void _clearActivityChipSafely() {
    if (_disposed || _activityChip.value == null) return;
    final binding = WidgetsBinding.instance;
    final phase = binding.schedulerPhase;
    if (phase == SchedulerPhase.persistentCallbacks ||
        phase == SchedulerPhase.midFrameMicrotasks) {
      binding.addPostFrameCallback((_) {
        if (!_disposed && !identical(_chipOwner, _owner)) {
          _chipOwner = null;
          _activityChip.value = null;
        }
      });
    } else {
      _chipOwner = null;
      _activityChip.value = null;
    }
  }

  /// Opens the find bar over the transcript.
  void openSearch() => _openSearch?.call();

  /// Opens the Markdown export preview for the loaded transcript.
  void exportTranscript() => _exportTranscript?.call();

  /// Opens the picker that loads an earlier session into this conversation.
  void resumeSession() => _resumeSession?.call();

  /// Opens the session configuration sheet (model, effort, mode, permissions).
  void openSettings() => _openSettings?.call();

  /// Opens the provider model-providers configuration sheet.
  void openModelProviders() => _openModelProviders?.call();

  /// Reconnects a detached or failed session.
  void reconnect() => _reconnect?.call();

  /// Opens the session rename dialog.
  void renameSession() => _renameSession?.call();

  /// Forks the current session into a new conversation.
  void forkSession() => _forkSession?.call();

  /// Signs out of the session's provider on this host.
  void signOut() => _signOut?.call();

  /// Routes actions to [owner] until it detaches.
  void attach(
    Object owner, {
    required VoidCallback openSearch,
    required VoidCallback exportTranscript,
    required VoidCallback resumeSession,
    VoidCallback? openSettings,
    VoidCallback? openModelProviders,
    VoidCallback? reconnect,
    VoidCallback? renameSession,
    VoidCallback? forkSession,
    VoidCallback? signOut,
  }) {
    final ownerChanged = !identical(_owner, owner);
    _owner = owner;
    _openSearch = openSearch;
    _exportTranscript = exportTranscript;
    _resumeSession = resumeSession;
    _openSettings = openSettings;
    _openModelProviders = openModelProviders;
    _reconnect = reconnect;
    _renameSession = renameSession;
    _forkSession = forkSession;
    _signOut = signOut;
    if (ownerChanged) {
      _clearActivityChipSafely();
    }
  }

  /// Stops routing actions to [owner], if it is still the attached one.
  void detach(Object owner) {
    if (!identical(_owner, owner)) return;
    _owner = null;
    _openSearch = null;
    _exportTranscript = null;
    _resumeSession = null;
    _openSettings = null;
    _openModelProviders = null;
    _reconnect = null;
    _renameSession = null;
    _forkSession = null;
    _signOut = null;
    _clearActivityChipSafely();
  }

  /// Releases the underlying listenables when the owning shell disposes.
  void dispose() {
    _disposed = true;
    _owner = null;
    _chipOwner = null;
    _activityChip.dispose();
  }
}
