import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/models/agent_launch_preset.dart';
import '../../domain/services/ssh_service.dart';
import '../../domain/services/tmux_service.dart';

/// Detects the agent CLIs on a connection's host for a list of its recent
/// sessions.
mixin InstalledToolsDetection<T extends ConsumerStatefulWidget>
    on ConsumerState<T> {
  /// The detected CLIs, or null until the first detection succeeds.
  Set<AgentLaunchTool>? installedTools;

  /// Whether a detection runs while [installedTools] is unknown.
  bool detectingInstalledTools = false;

  /// Whether a detection failed and the list has nothing better to show.
  bool installedToolsFailed = false;

  int _generation = 0;
  ValueListenable<Set<AgentLaunchTool>?>? _listenable;

  /// The connection to detect on, or null when it is gone.
  SshSession? get installedToolsSession;

  /// Whether the list was opened, and so follows detections made elsewhere.
  bool get followsInstalledTools;

  /// The agents the list offers, from [installedTools] and live windows.
  List<AgentLaunchTool> resolvedSessionTools();

  /// Called after every detection, even when it changed nothing.
  void onInstalledToolsDetected() {}

  /// Forgets the detected CLIs and any detection under way, without a rebuild.
  void resetInstalledTools() {
    _listenable?.removeListener(_handleUpdated);
    _listenable = null;
    installedTools = null;
    detectingInstalledTools = false;
    installedToolsFailed = false;
    _generation++;
  }

  @override
  void dispose() {
    resetInstalledTools();
    super.dispose();
  }

  void _handleUpdated() {
    if (!mounted || !followsInstalledTools) return;
    if (_listenable?.value case final updated?) _applyDetected(updated);
  }

  void _applyDetected(Set<AgentLaunchTool> detected) {
    if (!setEquals(installedTools, detected) ||
        detectingInstalledTools ||
        installedToolsFailed) {
      setState(() {
        installedTools = Set<AgentLaunchTool>.unmodifiable(detected);
        detectingInstalledTools = false;
        installedToolsFailed = false;
      });
    }
    onInstalledToolsDetected();
  }

  /// Detects the CLIs again. Pass [notify] false when a build follows anyway.
  void loadInstalledTools({bool notify = true, bool forceRefresh = false}) {
    final session = installedToolsSession;
    if (session == null) return;
    final tmuxService = ref.read(tmuxServiceProvider);
    final listenable = tmuxService.installedAgentToolsListenable(
      session.connectionId,
    );
    if (!identical(_listenable, listenable)) {
      _listenable?.removeListener(_handleUpdated);
      _listenable = listenable;
      listenable?.addListener(_handleUpdated);
    }
    final generation = ++_generation;
    final shouldShowLoading = installedTools == null;
    if (shouldShowLoading != detectingInstalledTools || installedToolsFailed) {
      void showLoading() {
        detectingInstalledTools = shouldShowLoading;
        installedToolsFailed = false;
      }

      if (notify) {
        setState(showLoading);
      } else {
        showLoading();
      }
    }
    unawaited(() async {
      try {
        final detected = forceRefresh
            ? await tmuxService.refreshInstalledAgentTools(session)
            : await tmuxService.detectInstalledAgentTools(session);
        if (!mounted || generation != _generation) return;
        _applyDetected(detected);
      } on Object {
        if (!mounted || generation != _generation) return;
        final shouldSurfaceFailure =
            installedTools == null || resolvedSessionTools().isEmpty;
        if (!detectingInstalledTools &&
            (!shouldSurfaceFailure || installedToolsFailed)) {
          return;
        }
        setState(() {
          detectingInstalledTools = false;
          if (shouldSurfaceFailure) installedToolsFailed = true;
        });
      }
    }());
  }
}
