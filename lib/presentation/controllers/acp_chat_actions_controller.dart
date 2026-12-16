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
    this.counter,
    this.counterLeads = false,
    this.muted = false,
  });

  /// Short status summary such as `1 queued`, `2 running`, or a task title.
  final String label;

  /// Optional mono task counter such as `3/7`.
  final String? counter;

  /// Whether [counter] precedes [label] (`3/7 Run tests`) instead of trailing
  /// after a dot separator (`2 running · 3/7`).
  final bool counterLeads;

  /// Semantic icon matching the ongoing-activity header.
  final IconData icon;

  /// Whether at least one activity is waiting on the user.
  final bool needsInput;

  /// Whether the chip shows a quiet completed or document state in muted ink
  /// instead of Signal Teal.
  final bool muted;

  /// Opens the full agent-work sheet for the active native chat.
  final VoidCallback onTap;

  /// Plain-text summary for semantics and tooltips.
  String get plainText {
    final count = counter;
    if (count == null || count.isEmpty) return label;
    if (label.isEmpty) return count;
    return counterLeads ? '$count $label' : '$label · $count';
  }

  /// Whether [other] displays the same icon, label, counter, and tone.
  bool matchesDisplay(AcpChatActivityChip? other) =>
      other != null &&
      other.label == label &&
      other.counter == counter &&
      other.counterLeads == counterLeads &&
      other.icon == icon &&
      other.needsInput == needsInput &&
      other.muted == muted;
}

/// Forwards transcript and session actions to the currently mounted native chat.
///
/// The terminal shell owns one of these and passes it to its embedded
/// conversation; its overflow menu calls these hooks when a native agent window
/// is active. Calls are ignored while no conversation is attached.
class AcpChatActionsController {
  /// Set [parentHandlesBack] when the host forwards a vetoed Back through
  /// [dismissOverlay] before handling its own controls.
  AcpChatActionsController({this.parentHandlesBack = false});

  /// Whether the embedding route owns Back dispatch.
  final bool parentHandlesBack;

  Object? _owner;
  bool Function()? _dismissOverlay;
  Object? _chipOwner;
  VoidCallback? _openSearch;
  VoidCallback? _openTasks;
  VoidCallback? _exportTranscript;
  VoidCallback? _resumeSession;
  VoidCallback? _restartSession;
  VoidCallback? _openSettings;
  VoidCallback? _openModelProviders;
  VoidCallback? _reconnect;
  VoidCallback? _renameSession;
  VoidCallback? _forkSession;
  VoidCallback? _refreshAuth;
  VoidCallback? _signOut;
  VoidCallback? _dropToTerminal;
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

  /// Closes a permission menu or chat search, if one is handling Back.
  bool dismissOverlay() => _dismissOverlay?.call() ?? false;

  /// Opens the find bar over the transcript.
  void openSearch() => _openSearch?.call();

  /// Opens the agent tasks and activity sheet focused on the tasks section.
  void openTasks() => _openTasks?.call();

  /// Opens the Markdown export preview for the loaded transcript.
  void exportTranscript() => _exportTranscript?.call();

  /// Opens the picker that loads an earlier session into this conversation.
  void resumeSession() => _resumeSession?.call();

  /// Restarts the agent process and resumes the current session.
  void restartSession() => _restartSession?.call();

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

  /// Asks the agent to refresh its sign-in status.
  void refreshAuth() => _refreshAuth?.call();

  /// Signs out of the session's provider on this host.
  void signOut() => _signOut?.call();

  /// Drops the active native ACP chat window back to a resumed terminal CLI.
  void dropToTerminal() => _dropToTerminal?.call();

  /// Routes actions to [owner] until it detaches.
  void attach(
    Object owner, {
    required VoidCallback openSearch,
    required VoidCallback exportTranscript,
    required VoidCallback resumeSession,
    bool Function()? dismissOverlay,
    VoidCallback? restartSession,
    VoidCallback? openTasks,
    VoidCallback? openSettings,
    VoidCallback? openModelProviders,
    VoidCallback? reconnect,
    VoidCallback? renameSession,
    VoidCallback? forkSession,
    VoidCallback? refreshAuth,
    VoidCallback? signOut,
    VoidCallback? dropToTerminal,
  }) {
    final ownerChanged = !identical(_owner, owner);
    _owner = owner;
    _openSearch = openSearch;
    _dismissOverlay = dismissOverlay;
    _openTasks = openTasks;
    _exportTranscript = exportTranscript;
    _resumeSession = resumeSession;
    _restartSession = restartSession;
    _openSettings = openSettings;
    _openModelProviders = openModelProviders;
    _reconnect = reconnect;
    _renameSession = renameSession;
    _forkSession = forkSession;
    _refreshAuth = refreshAuth;
    _signOut = signOut;
    _dropToTerminal = dropToTerminal;
    if (ownerChanged) {
      _clearActivityChipSafely();
    }
  }

  /// Stops routing actions to [owner], if it is still the attached one.
  void detach(Object owner) {
    if (!identical(_owner, owner)) return;
    _owner = null;
    _openSearch = null;
    _dismissOverlay = null;
    _openTasks = null;
    _exportTranscript = null;
    _resumeSession = null;
    _restartSession = null;
    _openSettings = null;
    _openModelProviders = null;
    _reconnect = null;
    _renameSession = null;
    _forkSession = null;
    _refreshAuth = null;
    _signOut = null;
    _dropToTerminal = null;
    _clearActivityChipSafely();
  }

  /// Releases the underlying listenables when the owning shell disposes.
  void dispose() {
    _disposed = true;
    _dismissOverlay = null;
    _owner = null;
    _chipOwner = null;
    _activityChip.dispose();
  }
}
