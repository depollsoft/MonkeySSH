// ignore_for_file: public_member_api_docs

import 'package:monkeyssh/domain/models/acp_native_preview.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/models/terminal_preview.dart';
import 'package:monkeyssh/domain/models/terminal_theme.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/domain/services/terminal_osc_color_overrides.dart';

/// Connections that a test sets and changes, without any SSH behind them.
class MutableActiveSessionsNotifier extends ActiveSessionsNotifier {
  MutableActiveSessionsNotifier({
    List<ActiveConnection> initialConnections = const <ActiveConnection>[],
    List<SshSession> initialSessions = const <SshSession>[],
  }) {
    _connections.addEntries(
      initialConnections.map(
        (connection) => MapEntry(connection.connectionId, connection),
      ),
    );
    _sessions.addEntries(
      initialSessions.map((session) => MapEntry(session.connectionId, session)),
    );
  }

  final Map<int, ActiveConnection> _connections = <int, ActiveConnection>{};
  final Map<int, SshSession> _sessions = <int, SshSession>{};
  final disconnectedConnectionIds = <int>[];

  @override
  Future<void> disconnect(int connectionId) async {
    disconnectedConnectionIds.add(connectionId);
  }

  @override
  Map<int, SshConnectionState> build() => {
    for (final connection in _connections.values)
      connection.connectionId: connection.state,
  };

  @override
  ConnectionAttemptStatus? getConnectionAttempt(int hostId) => null;

  @override
  List<int> getConnectionsForHost(int hostId) => _connections.values
      .where((connection) => connection.hostId == hostId)
      .map((connection) => connection.connectionId)
      .toList(growable: false);

  @override
  ActiveConnection? getActiveConnection(int connectionId) {
    // Production reads notifier state here, which Riverpod forbids in selectors.
    if (!state.containsKey(connectionId)) return null;
    return _connections[connectionId];
  }

  @override
  SshSession? getSession(int connectionId) => _sessions[connectionId];

  @override
  List<ActiveConnection> getActiveConnections() =>
      _connections.values.toList(growable: false);

  @override
  void updateConnectionSessionTitle(int connectionId, String? sessionTitle) {
    final existing = _connections[connectionId];
    if (existing == null) return;
    final normalizedTitle = sessionTitle?.trim();
    final nextSessionTitle = normalizedTitle == null || normalizedTitle.isEmpty
        ? null
        : normalizedTitle;
    if (existing.sessionTitle == nextSessionTitle) return;
    _connections[connectionId] = ActiveConnection(
      connectionId: existing.connectionId,
      hostId: existing.hostId,
      state: existing.state,
      createdAt: existing.createdAt,
      config: existing.config,
      preview: existing.preview,
      previewSnapshot: existing.previewSnapshot,
      terminalTheme: existing.terminalTheme,
      sessionTitle: nextSessionTitle,
      windowTitle: existing.windowTitle,
      iconName: existing.iconName,
      workingDirectory: existing.workingDirectory,
      shellStatus: existing.shellStatus,
      lastExitCode: existing.lastExitCode,
      remoteMuxBackend: existing.remoteMuxBackend,
      remoteMuxSessionName: existing.remoteMuxSessionName,
      terminalThemeLightId: existing.terminalThemeLightId,
      terminalThemeDarkId: existing.terminalThemeDarkId,
    );
    state = {...state};
  }

  void setActiveConnections(List<ActiveConnection> connections) {
    _connections
      ..clear()
      ..addEntries(
        connections.map(
          (connection) => MapEntry(connection.connectionId, connection),
        ),
      );
    state = {
      for (final connection in connections)
        connection.connectionId: connection.state,
    };
  }

  void setSessions(List<SshSession> sessions) {
    _sessions
      ..clear()
      ..addEntries(
        sessions.map((session) => MapEntry(session.connectionId, session)),
      );
    state = {...state};
  }

  /// Updates the live preview metadata for [connection] and bumps only its
  /// preview revision without replacing [activeSessionsProvider.state].
  void updatePreviewOnly(ActiveConnection connection) {
    _connections[connection.connectionId] = connection;
    ref
        .read(connectionPreviewRevisionProvider.notifier)
        .bump(connection.connectionId);
  }
}

/// A connection to `alpha.example.com`.
ActiveConnection buildActiveConnection({
  required int connectionId,
  required int hostId,
  SshConnectionState state = SshConnectionState.connected,
  String? preview,
  TerminalPreviewSnapshot? previewSnapshot,
  AcpNativePreviewSnapshot? nativeAcpPreviewSnapshot,
  TerminalThemeData? terminalTheme,
  TerminalOscColorOverridesSnapshot? terminalColorOverrides,
  String? sessionTitle,
  String? windowTitle,
  String? iconName,
  RemoteMuxBackend? remoteMuxBackend,
  String? remoteMuxSessionName,
}) => ActiveConnection(
  connectionId: connectionId,
  hostId: hostId,
  state: state,
  createdAt: DateTime(2026),
  config: const SshConnectionConfig(
    hostname: 'alpha.example.com',
    port: 22,
    username: 'root',
  ),
  preview: preview,
  previewSnapshot: previewSnapshot,
  nativeAcpPreviewSnapshot: nativeAcpPreviewSnapshot,
  terminalTheme: terminalTheme,
  terminalColorOverrides: terminalColorOverrides,
  sessionTitle: sessionTitle,
  windowTitle: windowTitle,
  iconName: iconName,
  remoteMuxBackend: remoteMuxBackend,
  remoteMuxSessionName: remoteMuxSessionName,
);
