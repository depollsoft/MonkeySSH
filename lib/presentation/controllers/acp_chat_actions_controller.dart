/// Lets a containing shell trigger native chat actions that the embedded
/// conversation has no app bar of its own to offer.
library;

import 'package:flutter/foundation.dart';

/// Forwards transcript and session actions to the currently mounted native chat.
///
/// The terminal shell owns one of these and passes it to its embedded
/// conversation; its overflow menu calls these hooks when a native agent window
/// is active. Calls are ignored while no conversation is attached.
class AcpChatActionsController {
  Object? _owner;
  VoidCallback? _openSearch;
  VoidCallback? _exportTranscript;
  VoidCallback? _resumeSession;
  VoidCallback? _openSettings;
  VoidCallback? _openModelProviders;
  VoidCallback? _reconnect;
  VoidCallback? _renameSession;
  VoidCallback? _forkSession;
  VoidCallback? _signOut;

  /// Whether a conversation is attached to receive actions.
  bool get isAttached => _owner != null;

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
  }
}
