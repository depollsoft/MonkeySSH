import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/models/agent_launch_preset.dart';
import '../../domain/models/host_project.dart';
import '../../domain/models/monetization.dart';
import '../../domain/models/remote_multiplexer.dart';
import '../../domain/models/terminal_themes.dart';
import '../../domain/services/home_screen_shortcut_service.dart';
import '../../domain/services/monetization_service.dart';
import '../../domain/services/settings_service.dart';
import '../../domain/services/ssh_service.dart';
import '../../domain/services/terminal_theme_service.dart';
import '../widgets/connection_preview_snippet.dart';

/// Arguments for [hostRowDataProvider].
///
/// [hostId] identifies the host. [lightThemeId] and [darkThemeId] are the
/// host-specific terminal theme overrides (nullable). [isDark] is the current
/// brightness, derived from [Theme.of(context).brightness].
typedef HostRowProviderArgs = ({
  int hostId,
  String? lightThemeId,
  String? darkThemeId,
  bool isDark,
});

/// Value-equal snapshot of all reactive data required to render one host row.
///
/// All fields use primitive or value-equal types so that Riverpod's equality
/// check can skip widget rebuilds when nothing relevant to this host changed.
@immutable
final class HostRowData {
  /// Creates a [HostRowData].
  const HostRowData({
    required this.connectionIds,
    required this.isConnected,
    required this.isConnectionStarting,
    required this.previewEntries,
    required this.isPinnedToHomeScreen,
    required this.hasHostThemeAccess,
    this.connectionAttemptMessage,
  });

  /// Active connection IDs for this host, oldest first.
  final List<int> connectionIds;

  /// Whether any connection is in [SshConnectionState.connected].
  final bool isConnected;

  /// Whether a connection is being established or actively progressing.
  final bool isConnectionStarting;

  /// Latest progress message while a connection attempt is in progress.
  ///
  /// Non-null only when a connect or reconnect attempt is actively progressing.
  final String? connectionAttemptMessage;

  /// Preview cards for each active connection, in connection-ID order.
  final List<ConnectionPreviewStackEntry> previewEntries;

  /// Whether this host is pinned to the OS home screen (iOS/macOS shortcuts).
  final bool isPinnedToHomeScreen;

  /// Whether the current plan allows per-host terminal theme overrides.
  final bool hasHostThemeAccess;

  /// Convenience: number of active connections.
  int get connectionCount => connectionIds.length;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is HostRowData &&
        listEquals(other.connectionIds, connectionIds) &&
        other.isConnected == isConnected &&
        other.isConnectionStarting == isConnectionStarting &&
        other.connectionAttemptMessage == connectionAttemptMessage &&
        listEquals(other.previewEntries, previewEntries) &&
        other.isPinnedToHomeScreen == isPinnedToHomeScreen &&
        other.hasHostThemeAccess == hasHostThemeAccess;
  }

  @override
  int get hashCode => Object.hash(
    Object.hashAll(connectionIds),
    isConnected,
    isConnectionStarting,
    connectionAttemptMessage,
    Object.hashAll(previewEntries),
    isPinnedToHomeScreen,
    hasHostThemeAccess,
  );
}

/// Active connections in display order, independent of preview refreshes.
final connectionIdsProvider = NotifierProvider.autoDispose(
  () => _ConnectionIdsNotifier(null),
);

/// One host's connections, oldest first, independent of preview refreshes.
final _hostConnectionIdsProvider = NotifierProvider.autoDispose
    .family<_ConnectionIdsNotifier, List<int>, int>(_ConnectionIdsNotifier.new);

class _ConnectionIdsNotifier extends Notifier<List<int>> {
  _ConnectionIdsNotifier(this._hostId);

  final int? _hostId;

  @override
  List<int> build() {
    ref.watch(activeSessionsProvider);
    final sessions = ref.read(activeSessionsProvider.notifier);
    final hostId = _hostId;
    return List.unmodifiable(
      hostId == null
          ? sessions.getActiveConnections().map(
              (connection) => connection.connectionId,
            )
          : sessions.getConnectionsForHost(hostId),
    );
  }

  @override
  bool updateShouldNotify(List<int> previous, List<int> next) =>
      !listEquals(previous, next);
}

/// Theme context for a single connection preview.
typedef ConnectionPreviewProviderArgs = ({
  int connectionId,
  String? lightThemeId,
  String? darkThemeId,
  bool isDark,
});

/// Connection metadata read outside Riverpod selector callbacks.
final activeConnectionProvider = Provider.autoDispose
    .family<ActiveConnection?, int>((ref, connectionId) {
      ref.watch(activeSessionsProvider);
      return ref
          .read(activeSessionsProvider.notifier)
          .getActiveConnection(connectionId);
    });

/// A restored login can gain a project without changing its ID or SSH state.
/// Publish an immutable assignment so title and preview changes leave the
/// project list and connection groups alone.
final connectionProjectProvider = Provider.autoDispose
    .family<
      ({
        int hostId,
        Object client,
        HostProject project,
        RemoteMuxBackend? backend,
      })?,
      int
    >((ref, id) {
      ref.watch(activeSessionsProvider);
      final session = ref.read(activeSessionsProvider.notifier).getSession(id);
      final project = session?.project;
      if (session == null || project == null) return null;
      return (
        hostId: session.hostId,
        client: session.client,
        project: project,
        backend: session.projectBackend,
      );
    });

/// The project or workspace a connection has open, or null while unknown or
/// once it has left its multiplexer.
///
/// A terminal can switch between saved workspaces, so the one it is attached
/// to wins over the project it was opened for, even in another multiplexer.
/// Plain shells keep their project whatever the user starts inside them.
final connectionWorkspaceProvider = Provider.autoDispose.family<String?, int>((
  ref,
  id,
) {
  final assignment = ref.watch(connectionProjectProvider(id));
  final attached = ref.watch(
    activeConnectionProvider(id)
        .select((c) => (c?.remoteMuxBackend, c?.remoteMuxSessionName?.trim())),
  );
  final name = attached.$2 == null || attached.$2!.isEmpty ? null : attached.$2;
  if (assignment == null) return name;
  if (assignment.backend == null) return assignment.project.name;
  // Leaving a multiplexer clears the attachment watched above.
  final session = ref.read(activeSessionsProvider.notifier).getSession(id);
  if (session?.hasLeftMux ?? false) return null;
  return attached.$1 == null
      ? assignment.project.name
      : name ?? assignment.project.name;
});

/// Attachments whose workspace is already visible on a newer connection.
/// The window list and waiting queue must share the owner. A configured
/// default cannot tell us which workspace is actually open.
final secondaryMuxAttachmentsProvider = Provider.autoDispose<Set<int>>((ref) {
  final ids = ref.watch(connectionIdsProvider);
  if (ids.length < 2) return const {};
  // A saved host can be edited while its old SSH connection is still live.
  final owners = <(int, String, String), ({int id, DateTime opened})>{};
  final secondary = <int>{};
  for (final id in ids) {
    final candidate = ref.watch(
      activeConnectionProvider(id).select((c) {
        if (c == null ||
            c.state != SshConnectionState.connected ||
            c.remoteMuxBackend != RemoteMuxBackend.monkeyMux) {
          return null;
        }
        final name = c.remoteMuxSessionName?.trim();
        if (name == null || name.isEmpty) return null;
        return (
          workspace: (c.hostId, c.endpointKey, name),
          opened: c.createdAt,
        );
      }),
    );
    if (candidate == null) continue;
    final existing = owners[candidate.workspace];
    if (existing == null || candidate.opened.isAfter(existing.opened)) {
      if (existing != null) secondary.add(existing.id);
      owners[candidate.workspace] = (id: id, opened: candidate.opened);
    } else {
      secondary.add(id);
    }
  }
  // Sets are equal only to themselves, and a new one rebuilds every row.
  return secondary.isEmpty ? const {} : Set.unmodifiable(secondary);
});

/// Value-equal preview shared by host and connection rows. It is kept live only
/// inside a `ConnectionPreviewViewer`.
final connectionPreviewProvider = Provider.autoDispose
    .family<ConnectionPreviewStackEntry, ConnectionPreviewProviderArgs>((
      ref,
      args,
    ) {
      ref.watch(connectionPreviewRevisionForProvider(args.connectionId));
      final metadata = ref.watch(
        activeConnectionProvider(args.connectionId).select(
          (connection) => (
            state: connection?.state ?? SshConnectionState.connected,
            terminalTheme: connection?.terminalTheme,
            terminalColorOverrides: connection?.terminalColorOverrides,
            sessionTitle: connection?.sessionTitle,
            windowTitle: connection?.windowTitle,
            iconName: connection?.iconName,
            workingDirectory: connection?.workingDirectory,
            shellStatus: connection?.shellStatus,
            lastExitCode: connection?.lastExitCode,
            lightThemeId: connection?.terminalThemeLightId,
            darkThemeId: connection?.terminalThemeDarkId,
            preview: connection?.preview,
            previewSnapshot: connection?.previewSnapshot,
            nativeAcpPreviewSnapshot: connection?.nativeAcpPreviewSnapshot,
          ),
        ),
      );
      final liveConnection = ref
          .read(activeSessionsProvider.notifier)
          .getActiveConnection(args.connectionId);
      final monetizationState =
          ref.watch(monetizationStateProvider).asData?.value ??
          ref.read(monetizationServiceProvider).currentState;
      final hasHostThemeAccess = monetizationState.allowsFeature(
        MonetizationFeature.hostSpecificThemes,
      );
      final themesAsync = ref.watch(allTerminalThemesProvider);
      return buildConnectionPreviewStackEntry(
        connectionId: args.connectionId,
        state: liveConnection != null ? liveConnection.state : metadata.state,
        brightness: args.isDark ? Brightness.dark : Brightness.light,
        themeSettings: ref.watch(terminalThemeSettingsProvider),
        availableThemes: themesAsync.asData?.value ?? TerminalThemes.all,
        availableThemesLoaded: themesAsync.hasValue,
        preview: liveConnection != null
            ? liveConnection.preview
            : metadata.preview,
        previewSnapshot: liveConnection != null
            ? liveConnection.previewSnapshot
            : metadata.previewSnapshot,
        nativeAcpPreviewSnapshot: liveConnection != null
            ? liveConnection.nativeAcpPreviewSnapshot
            : metadata.nativeAcpPreviewSnapshot,
        activeTerminalTheme: liveConnection != null
            ? liveConnection.terminalTheme
            : metadata.terminalTheme,
        terminalColorOverrides: liveConnection != null
            ? liveConnection.terminalColorOverrides
            : metadata.terminalColorOverrides,
        sessionTitle: liveConnection != null
            ? liveConnection.sessionTitle
            : metadata.sessionTitle,
        windowTitle: liveConnection != null
            ? liveConnection.windowTitle
            : metadata.windowTitle,
        iconName: liveConnection != null
            ? liveConnection.iconName
            : metadata.iconName,
        workingDirectory: liveConnection != null
            ? liveConnection.workingDirectory
            : metadata.workingDirectory,
        shellStatus: liveConnection != null
            ? liveConnection.shellStatus
            : metadata.shellStatus,
        lastExitCode: liveConnection != null
            ? liveConnection.lastExitCode
            : metadata.lastExitCode,
        hostLightThemeId: hasHostThemeAccess ? args.lightThemeId : null,
        hostDarkThemeId: hasHostThemeAccess ? args.darkThemeId : null,
        connectionLightThemeId: liveConnection != null
            ? liveConnection.terminalThemeLightId
            : metadata.lightThemeId,
        connectionDarkThemeId: liveConnection != null
            ? liveConnection.terminalThemeDarkId
            : metadata.darkThemeId,
      );
    });

/// Value-equal reactive data for one host row.
final hostRowDataProvider = Provider.autoDispose
    .family<HostRowData, HostRowProviderArgs>((ref, args) {
      final connectionIds = ref.watch(_hostConnectionIdsProvider(args.hostId));
      final sessions = ref.read(activeSessionsProvider.notifier);
      final status = ref.watch(
        activeSessionsProvider.select((states) {
          final attempt = sessions.getConnectionAttempt(args.hostId);
          final attemptInProgress = attempt?.isInProgress ?? false;
          final hostStates = connectionIds.map((id) => states[id]);
          return (
            isConnected: hostStates.contains(SshConnectionState.connected),
            isConnectionStarting:
                attemptInProgress ||
                hostStates.any(
                  (s) =>
                      s == SshConnectionState.connecting ||
                      s == SshConnectionState.authenticating,
                ),
            message: attemptInProgress ? attempt!.latestMessage : null,
          );
        }),
      );

      // Monetization: whether per-host theme overrides are unlocked.
      final monetizationState =
          ref.watch(monetizationStateProvider).asData?.value ??
          ref.read(monetizationServiceProvider).currentState;
      final hasHostThemeAccess = monetizationState.allowsFeature(
        MonetizationFeature.hostSpecificThemes,
      );

      // Home-screen pin state for this specific host.
      final pinnedIds =
          ref.watch(pinnedHomeScreenShortcutHostIdsProvider).asData?.value ??
          const <int>{};
      final isPinnedToHomeScreen =
          supportsHomeScreenShortcutActions && pinnedIds.contains(args.hostId);

      final previewEntries = connectionIds
          .map(
            (connectionId) => ref.watch(
              connectionPreviewProvider((
                connectionId: connectionId,
                lightThemeId: args.lightThemeId,
                darkThemeId: args.darkThemeId,
                isDark: args.isDark,
              )),
            ),
          )
          .toList(growable: false);

      return HostRowData(
        connectionIds: connectionIds,
        isConnected: status.isConnected,
        isConnectionStarting: status.isConnectionStarting,
        connectionAttemptMessage: status.message,
        previewEntries: previewEntries,
        isPinnedToHomeScreen: isPinnedToHomeScreen,
        hasHostThemeAccess: hasHostThemeAccess,
      );
    });

/// Saved launch presets, decoded once for all visible host badges.
final agentLaunchPresetMapProvider =
    StreamProvider.autoDispose<Map<String, AgentLaunchPreset>>(
      (ref) => ref
          .watch(settingsServiceProvider)
          .watchString(SettingKeys.agentLaunchPresets)
          .distinct()
          .map(_decodeAgentLaunchPresets),
    );

Map<String, AgentLaunchPreset> _decodeAgentLaunchPresets(String? value) {
  if (value == null) return const {};
  try {
    final decoded = jsonDecode(value);
    if (decoded is! Map<String, dynamic>) return const {};
    final presets = <String, AgentLaunchPreset>{};
    for (final entry in decoded.entries) {
      final value = entry.value;
      if (value is! Map<String, dynamic>) continue;
      final preset = AgentLaunchPreset.tryFromJson(value);
      if (preset != null) presets[entry.key] = preset;
    }
    return presets;
  } on FormatException {
    return const {};
  }
}

/// Value-equal preset fields that affect a host's mux badge.
typedef HostAgentBadgePreferences = ({
  String? toolName,
  RemoteMuxBackend? muxBackend,
  String? sessionName,
});

/// Selects only the preset fields used by one host's mux badge.
final hostAgentBadgePreferencesProvider = Provider.autoDispose
    .family<AsyncValue<HostAgentBadgePreferences>, int>(
      (ref, hostId) => ref.watch(
        agentLaunchPresetMapProvider.select(
          (presets) => presets.whenData((presets) {
            final preset = presets[hostId.toString()];
            final sessionName = preset?.tmuxSessionName?.trim();
            final hasSessionName = sessionName?.isNotEmpty ?? false;
            return (
              toolName: preset?.tool.discoveredSessionToolName,
              muxBackend: hasSessionName
                  ? preset?.effectiveRemoteMuxBackend
                  : null,
              sessionName: hasSessionName ? sessionName : null,
            );
          }),
        ),
      ),
    );
