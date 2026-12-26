// Shared UI/presentation test fixtures and lightweight fakes.

import 'dart:async';

import 'package:dartssh2/dartssh2.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/models/monetization.dart';
import 'package:monkeyssh/domain/services/auth_service.dart';
import 'package:monkeyssh/domain/services/home_screen_shortcut_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/domain/services/transfer_intent_service.dart';
import 'package:monkeyssh/presentation/screens/sftp_browser_view.dart';

import 'mocks.dart';

/// Default free-tier [MonetizationState] for widget/presentation tests.
const freeMonetizationState = MonetizationState(
  billingAvailability: MonetizationBillingAvailability.available,
  entitlements: MonetizationEntitlements.free(),
  offers: [],
  debugUnlockAvailable: false,
  debugUnlocked: false,
);

/// Default Pro-tier [MonetizationState] for widget/presentation tests.
const proMonetizationState = MonetizationState(
  billingAvailability: MonetizationBillingAvailability.available,
  entitlements: MonetizationEntitlements.pro(),
  offers: [],
  debugUnlockAvailable: false,
  debugUnlocked: false,
);

/// Creates a [MockMonetizationService] stubbed with [state].
MockMonetizationService createMockMonetizationService({
  MonetizationState state = freeMonetizationState,
}) {
  final service = MockMonetizationService();
  when(() => service.currentState).thenReturn(state);
  return service;
}

/// [MockSshClient] with a no-op [close] override so `SshSession.close()` works
/// without explicit stubbing.
class ClosableMockSshClient extends MockSshClient {
  @override
  Future<void> close() async {}
}

/// An [AuthStateNotifier] that starts at [initial] and changes only when a test
/// sets [current].
class TestAuthStateNotifier extends AuthStateNotifier {
  TestAuthStateNotifier([this.initial = AuthState.unlocked]);

  final AuthState initial;

  @override
  AuthState build() => initial;

  AuthState get current => state;
  set current(AuthState value) => state = value;
}

/// Configurable [ActiveSessionsNotifier] for widget tests that need zero, one,
/// or more active sessions without touching real SSH sockets.
class TestActiveSessionsNotifier extends ActiveSessionsNotifier {
  /// Creates a notifier over [sessions], which the test may still change.
  TestActiveSessionsNotifier({
    List<SshSession> sessions = const <SshSession>[],
    Map<int, SshConnectionState>? states,
  }) : _sessions = sessions,
       _initialStates = states;

  final List<SshSession> _sessions;
  final Map<int, SshConnectionState>? _initialStates;

  @override
  Map<int, SshConnectionState> build() =>
      _initialStates ??
      <int, SshConnectionState>{
        for (final session in _sessions)
          session.connectionId: SshConnectionState.connected,
      };

  @override
  SshSession? getSession(int connectionId) => _sessions
      .where((session) => session.connectionId == connectionId)
      .firstOrNull;

  @override
  List<int> getConnectionsForHost(int hostId) => [
    for (final session in _sessions)
      if (session.hostId == hostId) session.connectionId,
  ];

  @override
  Future<void> syncBackgroundStatus() async {}
}

/// In-memory [SftpBrowserViewStore] for SFTP widget tests, with an optional
/// [filterReadGate] to pause filter restoration.
class MemorySftpBrowserViewStore implements SftpBrowserViewStore {
  /// Saved per-host browser view settings.
  final saved = <int, SftpBrowserViewSettings>{};

  /// Saved per-host filter states.
  final filters = <int, SftpBrowserFilter>{};

  /// Optional gate pausing [loadFilter] until completed.
  Completer<void>? filterReadGate;

  @override
  Future<SftpBrowserViewSettings> load(int hostId) async =>
      saved[hostId] ?? const SftpBrowserViewSettings();

  @override
  Future<void> save(int hostId, SftpBrowserViewSettings settings) async {
    saved[hostId] = settings;
  }

  @override
  Future<SftpBrowserFilter?> loadFilter(int hostId) async {
    final savedFilter = filters[hostId];
    await filterReadGate?.future;
    return savedFilter;
  }

  @override
  Future<void> saveFilter(int hostId, SftpBrowserFilter? filter) async {
    if (filter == null) {
      filters.remove(hostId);
    } else {
      filters[hostId] = filter;
    }
  }
}

/// No-op [TransferIntentService] for home screen widget tests.
class NoopTransferIntentService extends TransferIntentService {
  @override
  Stream<String> get incomingPayloads => const Stream<String>.empty();

  @override
  Future<String?> consumeIncomingTransferPayload() async => null;

  @override
  Future<void> dispose() async {}
}

/// No-op [HomeScreenShortcutService] for home screen widget tests.
class NoopHomeScreenShortcutService extends HomeScreenShortcutService {
  @override
  Stream<int> get hostLaunches => const Stream<int>.empty();

  @override
  Future<void> initialize() async {}

  @override
  Future<void> updateShortcuts({
    required List<Host> hosts,
    required Set<int> pinnedHostIds,
  }) async {}

  @override
  Future<void> dispose() async {}
}

/// Builds a local [PortForward] that starts with its host.
PortForward testPortForward({
  int id = 1,
  int hostId = 10,
  String name = 'Web',
  String forwardType = 'local',
  String localHost = '127.0.0.1',
  int localPort = 8080,
  String remoteHost = 'localhost',
  int remotePort = 80,
  bool autoStart = true,
}) => PortForward(
  id: id,
  name: name,
  hostId: hostId,
  forwardType: forwardType,
  localHost: localHost,
  localPort: localPort,
  remoteHost: remoteHost,
  remotePort: remotePort,
  autoStart: autoStart,
  createdAt: DateTime(2026),
);

/// Builds a SOCKS [PortForward] on a port that the system picks.
PortForward testSocksForward({
  int id = 7,
  int hostId = 42,
  String name = 'Office',
  String localHost = '127.0.0.1',
}) => testPortForward(
  id: id,
  hostId: hostId,
  name: name,
  forwardType: 'dynamic',
  localHost: localHost,
  localPort: 0,
  remoteHost: '',
  remotePort: 0,
  autoStart: false,
);

/// Builds a [Host] fixture with sensible defaults for all required columns.
Host testHost({
  int id = 1,
  String label = 'Alpha',
  String hostname = 'alpha.example.com',
  int port = 22,
  String username = 'root',
  String? password,
  int? keyId,
  int? groupId,
  int? jumpHostId,
  String? skipJumpHostOnSsids,
  bool isFavorite = false,
  String? color,
  String? notes,
  String? tags,
  DateTime? createdAt,
  DateTime? updatedAt,
  DateTime? lastConnectedAt,
  String? terminalThemeLightId,
  String? terminalThemeDarkId,
  String? terminalFontFamily,
  String? autoConnectCommand,
  int? autoConnectSnippetId,
  bool autoConnectRequiresConfirmation = false,
  String? tmuxSessionName,
  String? tmuxWorkingDirectory,
  String? tmuxExtraFlags,
  String? remoteMuxBackend,
  bool autoForwardPorts = false,
  String? portProxyName,
  int sortOrder = 0,
  bool notifyAgentAttention = true,
  bool notifyAgentFinished = true,
  bool notifyWindowAlerts = true,
  bool notifyShellNotifications = true,
  bool pushWhenClosed = true,
  bool agentHandoff = false,
  bool agentOrchestrator = false,
}) {
  final timestamp = createdAt ?? DateTime(2026);
  return Host(
    id: id,
    label: label,
    hostname: hostname,
    port: port,
    username: username,
    password: password,
    keyId: keyId,
    groupId: groupId,
    jumpHostId: jumpHostId,
    skipJumpHostOnSsids: skipJumpHostOnSsids,
    isFavorite: isFavorite,
    color: color,
    notes: notes,
    tags: tags,
    createdAt: timestamp,
    updatedAt: updatedAt ?? timestamp,
    lastConnectedAt: lastConnectedAt,
    terminalThemeLightId: terminalThemeLightId,
    terminalThemeDarkId: terminalThemeDarkId,
    terminalFontFamily: terminalFontFamily,
    autoConnectCommand: autoConnectCommand,
    autoConnectSnippetId: autoConnectSnippetId,
    autoConnectRequiresConfirmation: autoConnectRequiresConfirmation,
    tmuxSessionName: tmuxSessionName,
    tmuxWorkingDirectory: tmuxWorkingDirectory,
    tmuxExtraFlags: tmuxExtraFlags,
    remoteMuxBackend: remoteMuxBackend,
    autoForwardPorts: autoForwardPorts,
    portProxyName: portProxyName,
    sortOrder: sortOrder,
    notifyAgentAttention: notifyAgentAttention,
    notifyAgentFinished: notifyAgentFinished,
    notifyWindowAlerts: notifyWindowAlerts,
    notifyShellNotifications: notifyShellNotifications,
    pushWhenClosed: pushWhenClosed,
    agentHandoff: agentHandoff,
    agentOrchestrator: agentOrchestrator,
  );
}

/// A plain [SshSession] over [client], on port 22.
SshSession testSshSession(
  SSHClient client, {
  int connectionId = 1,
  int hostId = 1,
  String hostname = 'example.com',
  String username = 'tester',
}) => SshSession(
  connectionId: connectionId,
  hostId: hostId,
  client: client,
  config: SshConnectionConfig(hostname: hostname, port: 22, username: username),
);

/// An in-memory [AppDatabase] that closes after the test.
AppDatabase openTestDatabase() {
  final database = AppDatabase.forTesting(NativeDatabase.memory());
  addTearDown(database.close);
  return database;
}
