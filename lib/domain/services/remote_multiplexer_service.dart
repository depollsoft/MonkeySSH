import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/terminal_backend.dart';
import '../models/terminal_theme.dart';
import '../models/tmux_state.dart';
import 'ssh_exec_queue.dart';
import 'ssh_service.dart';
import 'tmux_service.dart';

/// User-facing failure raised when a MonkeyMux window layout edit cannot be
/// applied or confirmed.
@immutable
class MonkeyMuxWindowLayoutException implements Exception {
  /// Creates a layout exception with a concise user-facing [message].
  const MonkeyMuxWindowLayoutException(
    this.message, {
    this.isTransportError = false,
  });

  /// Concise explanation suitable for transient UI feedback.
  final String message;

  /// Whether the failure came from a timeout or dropped connection rather than
  /// a definitive server rejection.
  final bool isTransportError;

  @override
  String toString() => 'MonkeyMuxWindowLayoutException: $message';
}

/// Optional window pinning and manual ordering capability for multiplexers
/// that advertise `window-layout-v1`.
abstract interface class RemoteMultiplexerWindowLayoutService {
  /// Returns a listenable tracking whether the live server for [sessionName]
  /// supports window pinning and reordering, or null when unsupported.
  ValueListenable<bool>? windowLayoutSupportListenable(
    SshSession session,
    String sessionName,
  );

  /// Pins or unpins [windowId], updating the displayed list optimistically and
  /// reconciling with the server.
  Future<void> pinWindow(
    SshSession session,
    String sessionName, {
    required String windowId,
    required bool pinned,
  });

  /// Moves [windowId] within its [expectedPinned] partition to sit immediately
  /// before [beforeWindowId], or at the end of that partition when null.
  Future<void> moveWindow(
    SshSession session,
    String sessionName, {
    required String windowId,
    required bool expectedPinned,
    required String? beforeWindowId,
  });
}

/// Common app-side surface for remote terminal multiplexers.
abstract interface class RemoteMultiplexerService {
  /// Returns the detected backend version for the active remote multiplexer.
  ///
  /// The returned value excludes the backend name and is null when the version
  /// cannot be determined without disrupting the active terminal.
  Future<String?> detectedVersion(
    SshSession session,
    String sessionName, {
    String? extraFlags,
  });

  /// Returns the current window list for [sessionName].
  Future<List<TmuxWindow>> listWindows(
    SshSession session,
    String sessionName, {
    String? extraFlags,
  });

  /// Watches remote window state changes for [sessionName].
  ///
  /// A widget that shows the titles of these windows belongs in a
  /// `WindowTitleViewer`: without one, MonkeyMux may only keep the active
  /// window's title current, and only if the collapsed window bar shows it.
  Stream<TmuxWindowChangeEvent> watchWindowChanges(
    SshSession session,
    String sessionName, {
    String? extraFlags,
  });

  /// Returns the active pane context, if the backend can report one.
  Future<TmuxPaneContext?> currentPaneContext(
    SshSession session,
    String sessionName, {
    SshExecPriority priority = SshExecPriority.normal,
    String? extraFlags,
  });

  /// Returns the active pane path, if available.
  Future<String?> currentPanePath(
    SshSession session,
    String sessionName, {
    SshExecPriority priority = SshExecPriority.normal,
    String? extraFlags,
  });

  /// Creates a new remote window.
  Future<void> createWindow(
    SshSession session,
    String sessionName, {
    String? command,
    String? name,
    String? workingDirectory,
    String? extraFlags,
  });

  /// Selects a remote window.
  ///
  /// [clientImageSignatures] maps Kitty image ids the client already holds to
  /// their content signature, so a backend that replays retained images (e.g.
  /// MonkeyMux) can skip re-transmitting ones the client can render from cache.
  Future<void> selectWindow(
    SshSession session,
    String sessionName,
    int windowIndex, {
    String? windowId,
    String? extraFlags,
    Map<int, int>? clientImageSignatures,
    bool suppressReplay = false,
  });

  /// Closes a remote window.
  Future<void> killWindow(
    SshSession session,
    String sessionName,
    int windowIndex, {
    String? windowId,
    String? extraFlags,
  });

  /// Returns whether short-lived exec control is cooling down.
  bool isExecChannelCoolingDown(SshSession session);

  /// Whether [runClientCommand] goes through the backend control channel
  /// rather than a separate SSH exec channel.
  bool get clientCommandsUseControlChannel;

  /// Runs a short-lived client command on the backend's best channel.
  ///
  /// [command] must already carry any working-directory wrapping.
  Future<TerminalClientCommandResult> runClientCommand(
    SshSession session,
    String sessionName,
    String command, {
    SshExecPriority priority = SshExecPriority.normal,
  });

  /// Verifies whether the visible terminal is attached to [sessionName].
  Future<bool> hasForegroundClientOrThrow(
    SshSession session,
    String sessionName, {
    String? extraFlags,
  });

  /// Returns the foreground multiplexer session name, if any.
  Future<String?> foregroundSessionNameOrThrow(
    SshSession session, {
    String? extraFlags,
  });

  /// Refreshes visible clients after a theme change.
  ///
  /// When [forceForegroundRedraw] is true, the multiplexer should force the
  /// active foreground TUI to fully repaint after delivering the theme hint,
  /// so agents that diff-repaint (e.g. Copilot CLI) re-emit explicitly-colored
  /// regions in the new theme instead of leaving stale "black bars".
  Future<void> refreshTerminalTheme(
    SshSession session,
    String sessionName,
    TerminalThemeData theme, {
    String? extraFlags,
    bool forceForegroundRedraw = false,
  });
}

/// tmux service provider for generic multiplexer consumers.
final tmuxRemoteMultiplexerServiceProvider = Provider<RemoteMultiplexerService>(
  (ref) => ref.watch(tmuxServiceProvider),
);
