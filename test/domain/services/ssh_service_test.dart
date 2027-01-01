import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

// ignore_for_file: public_member_api_docs

import 'package:dartssh2/dartssh2.dart';
import 'package:dartssh2/src/message/msg_channel.dart';
import 'package:dartssh2/src/ssh_channel.dart';
import 'package:dartssh2/src/ssh_message.dart';
// SSHUserInfoRequest/SSHUserInfoPrompt are not exported from the public API,
// but are needed to exercise the keyboard-interactive auth handler.
// ignore: implementation_imports
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/data/repositories/host_repository.dart';
import 'package:monkeyssh/data/repositories/key_repository.dart';
import 'package:monkeyssh/data/repositories/known_hosts_repository.dart';
import 'package:monkeyssh/data/repositories/port_forward_repository.dart';
import 'package:monkeyssh/data/security/secret_encryption_service.dart';
import 'package:monkeyssh/domain/models/acp_native_preview.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/host_notifications.dart';
import 'package:monkeyssh/domain/models/host_project.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/models/terminal_backend.dart';
import 'package:monkeyssh/domain/models/terminal_theme.dart';
import 'package:monkeyssh/domain/models/terminal_themes.dart' as monkey_themes;
import 'package:monkeyssh/domain/services/app_review_prompt_service.dart';
import 'package:monkeyssh/domain/services/background_ssh_service.dart';
import 'package:monkeyssh/domain/services/diagnostics_log_service.dart';
import 'package:monkeyssh/domain/services/host_key_verification.dart';
import 'package:monkeyssh/domain/services/host_notification_prefs_reader.dart';
import 'package:monkeyssh/domain/services/interactive_auth_prompt.dart';
import 'package:monkeyssh/domain/services/kitty_clipboard_protocol.dart';
import 'package:monkeyssh/domain/services/kitty_clipboard_service.dart';
import 'package:monkeyssh/domain/services/local_notification_service.dart';

import 'package:monkeyssh/domain/services/monkeymux_service.dart';
import 'package:monkeyssh/domain/services/openssh_key_generator.dart';
import 'package:monkeyssh/domain/services/port_forward_browser_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/domain/services/ssh_agent_forwarding.dart';
import 'package:monkeyssh/domain/services/ssh_exec_queue.dart';
import 'package:monkeyssh/domain/services/ssh_identity_cache.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/domain/services/telemetry_service.dart';
import 'package:monkeyssh/domain/services/terminal_command_mark_tracker.dart';
import 'package:monkeyssh/domain/services/terminal_notification.dart';
import 'package:monkeyssh/domain/services/user_engagement.dart';
import 'package:monkeyssh/domain/services/wifi_network_service.dart';
import 'package:xterm/xterm.dart';

import '../../helpers/mock_ssh_exec_session.dart';
import '../../helpers/mocks.dart';
import '../../helpers/powershell_test_helpers.dart';
import '../../helpers/recording_diagnostics_logger.dart';
import '../../helpers/ssh_key_fixtures.dart';

const _backgroundSshChannel = MethodChannel(
  'xyz.depollsoft.monkeyssh/ssh_service',
);
const _automaticPortWatcherSnapshotBeginMarker =
    '__monkeyssh_port_snapshot_begin__';
const _automaticPortWatcherSnapshotEndMarker =
    '__monkeyssh_port_snapshot_end__';
const _automaticPortDiscoveryUnavailableMarker =
    '__monkeyssh_port_discovery_unavailable__';

class _CapturingSshService extends SshService {
  _CapturingSshService({
    required super.hostRepository,
    required super.keyRepository,
    super.wifiNetworkService,
    super.wifiPermissionTimeout,
    super.onNonFatalError,
    super.agentForwardingResolver,
  });

  SshConnectionConfig? capturedConfig;
  SshConnectionResult result = const SshConnectionResult(
    success: false,
    error: 'stubbed',
  );

  @override
  Future<SshConnectionResult> connect(
    SshConnectionConfig config, {
    ConnectionProgressCallback? onProgress,
    bool isJumpHost = false,
    SshConnectionCancellationToken? cancellationToken,
  }) async {
    capturedConfig = config;
    return result;
  }
}

class _StubWifiNetworkService extends WifiNetworkService {
  _StubWifiNetworkService(
    this.ssid, {
    this.permissionStatus = WifiPermissionStatus.granted,
    this.permissionReply,
  });

  final String? ssid;
  final WifiPermissionStatus permissionStatus;

  /// When set, requestPermission returns this instead of answering at once.
  final Future<WifiPermissionStatus> Function()? permissionReply;
  int requestPermissionCallCount = 0;
  int getCurrentSsidCallCount = 0;

  @override
  Future<WifiPermissionStatus> requestPermission() async {
    requestPermissionCallCount++;
    return permissionReply?.call() ?? permissionStatus;
  }

  @override
  Future<String?> getCurrentSsid() async {
    getCurrentSsidCallCount++;
    return ssid;
  }
}

class _CountingKeyRepository extends KeyRepository {
  _CountingKeyRepository(
    super.db,
    super.secretEncryptionService, {
    this.returnNullOnGetById = false,
  });

  final bool returnNullOnGetById;
  int getAllCallCount = 0;

  @override
  Future<List<SshKey>> getAll() async {
    getAllCallCount++;
    return super.getAll();
  }

  @override
  Future<SshKeyLoadResult> getAllDecryptable() async {
    getAllCallCount++;
    return super.getAllDecryptable();
  }

  @override
  Future<SshKey?> getById(int id) async {
    if (returnNullOnGetById) {
      return null;
    }
    return super.getById(id);
  }
}

class _AuthenticationFixture {
  final client = MockSshClient();
  late final SshService service;
  SSHPasswordRequestHandler? capturedPassword;
  SSHUserInfoRequestHandler? capturedUserInfo;
  List<SSHKeyPair>? capturedIdentities;

  static Future<_AuthenticationFixture> create({
    required String hostname,
    required List<int> keyBytes,
    InteractiveAuthPromptHandler? promptHandler,
    HostRepository? hostRepository,
    SshIdentityCache? identityCache,
    int connections = 1,
  }) async {
    final fixture = _AuthenticationFixture();
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final knownHostsRepository = KnownHostsRepository(db);
    final hostKeyBytes = _ed25519HostKeyBlob(keyBytes);
    await _seedTrustedHost(
      knownHostsRepository,
      hostname: hostname,
      hostKeyBytes: hostKeyBytes,
    );
    final sockets = [
      for (var i = 0; i < connections; i++) _FakeHostKeySocket(hostKeyBytes),
    ];
    var socketIndex = 0;
    when(fixture.client.close).thenAnswer((_) async {});
    fixture.service = SshService(
      identityCache: identityCache,
      hostRepository: hostRepository,
      knownHostsRepository: knownHostsRepository,
      interactiveAuthPromptHandler: promptHandler,
      socketConnector: (host, port, {timeout}) async => sockets[socketIndex++],
      clientFactory:
          (
            socket, {
            required username,
            onVerifyHostKey,
            onPasswordRequest,
            onUserInfoRequest,
            identities,
            keepAliveInterval,
            requirePostQuantum = false,
          }) {
            fixture
              ..capturedIdentities = identities
              ..capturedPassword = onPasswordRequest
              ..capturedUserInfo = onUserInfoRequest;
            when(() => fixture.client.authenticated).thenAnswer((_) async {
              final bytes = await (socket as HostKeySource).hostKeyBytes;
              await onVerifyHostKey!(
                'ssh-ed25519',
                _hostKeyCallbackFingerprint(bytes),
              );
            });
            return fixture.client;
          },
    );
    return fixture;
  }
}

/// A destination behind a trusted jump host. After the user answers its
/// password prompt the destination drops the connection, or with
/// `hangTargetAuth` stops answering. [forward] answers each tunnel the jump
/// host is asked to open.
class _JumpReconnectFixture {
  final jumpClient = MockSshClient();
  int forwardCount = 0;
  late final SshService service;

  static final jumpKey = _ed25519HostKeyBlob([5, 1]);
  static final targetKey = _ed25519HostKeyBlob([5, 2]);

  static Future<_JumpReconnectFixture> create({
    required Future<SSHForwardChannel> Function(int forwardCount) forward,
    bool hangTargetAuth = false,
  }) async {
    final fixture = _JumpReconnectFixture();
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final knownHostsRepository = KnownHostsRepository(db);
    await _seedTrustedHost(
      knownHostsRepository,
      hostname: 'jump.example.com',
      hostKeyBytes: jumpKey,
    );
    await _seedTrustedHost(
      knownHostsRepository,
      hostname: 'target.example.com',
      hostKeyBytes: targetKey,
    );

    final jumpClient = fixture.jumpClient;
    when(() => jumpClient.forwardLocal('target.example.com', 22))
        .thenAnswer((_) => forward(++fixture.forwardCount));
    when(() => jumpClient.isClosed).thenReturn(false);
    when(jumpClient.close).thenAnswer((_) async {});
    var clientIndex = 0;

    fixture.service = SshService(
      knownHostsRepository: knownHostsRepository,
      interactiveAuthPromptHandler: (_) async => ['typed-secret'],
      reconnectAfterDropWindow: const Duration(milliseconds: 50),
      reconnectAfterDropRetryDelay: Duration.zero,
      socketConnector: (host, port, {timeout}) async =>
          _FakeHostKeySocket(jumpKey),
      clientFactory:
          (
            socket, {
            required username,
            onVerifyHostKey,
            onPasswordRequest,
            onUserInfoRequest,
            identities,
            keepAliveInterval,
            requirePostQuantum = false,
          }) {
            final isJump = clientIndex++ == 0;
            final client = isJump ? jumpClient : MockSshClient();
            when(client.close).thenAnswer((_) async {});
            when(() => client.authenticated).thenAnswer((_) async {
              final bytes = await (socket as HostKeySource).hostKeyBytes;
              await onVerifyHostKey!(
                'ssh-ed25519',
                _hostKeyCallbackFingerprint(bytes),
              );
              if (isJump) return;
              await onPasswordRequest!();
              if (hangTargetAuth) {
                return Completer<void>().future;
              }
              return Future<void>.error(
                SSHAuthAbortError('Connection closed before authentication'),
              );
            });
            return client;
          },
    );
    return fixture;
  }

  Future<SshConnectionResult> connect({
    Duration connectionTimeout = const Duration(seconds: 30),
  }) => service.connect(
    SshConnectionConfig(
      hostname: 'target.example.com',
      port: 22,
      username: 'target',
      connectionTimeout: connectionTimeout,
      jumpHost: const SshConnectionConfig(
        hostname: 'jump.example.com',
        port: 22,
        username: 'jump',
      ),
    ),
  );
}

/// What the server does on one connection of a [_ReconnectFixture], after the
/// host key is accepted. Throwing ends that connection.
typedef _ServerAuthStep = Future<void> Function(
  SSHPasswordRequestHandler? onPasswordRequest,
  SSHUserInfoRequestHandler? onUserInfoRequest,
);

/// A trusted host whose successive connections play [steps] in order.
class _ReconnectFixture {
  final clients = <MockSshClient>[];
  final sockets = <_FakeHostKeySocket>[];
  final socketTimeouts = <Duration?>[];
  int socketCount = 0;
  late final SshService service;

  static const config = SshConnectionConfig(
    hostname: 'reconnect.example.com',
    port: 22,
    username: 'tester',
  );

  static const shortTimeoutConfig = SshConnectionConfig(
    hostname: 'reconnect.example.com',
    port: 22,
    username: 'tester',
    connectionTimeout: Duration(milliseconds: 40),
  );

  static Future<_ReconnectFixture> create({
    required List<_ServerAuthStep> steps,
    InteractiveAuthPromptHandler? promptHandler,
    Set<int> refusedSockets = const {},
    int? changedHostKeySocket,
    Duration reconnectWindow = const Duration(seconds: 45),
    Duration retryDelay = Duration.zero,
  }) async {
    final fixture = _ReconnectFixture();
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final knownHostsRepository = KnownHostsRepository(db);
    final hostKeyBytes = _ed25519HostKeyBlob([3, 1, 4]);
    await _seedTrustedHost(
      knownHostsRepository,
      hostname: config.hostname,
      hostKeyBytes: hostKeyBytes,
    );
    fixture.service = SshService(
      knownHostsRepository: knownHostsRepository,
      interactiveAuthPromptHandler: promptHandler,
      reconnectAfterDropWindow: reconnectWindow,
      reconnectAfterDropRetryDelay: retryDelay,
      socketConnector: (host, port, {timeout}) async {
        fixture.socketCount++;
        fixture.socketTimeouts.add(timeout);
        if (refusedSockets.contains(fixture.socketCount)) {
          throw const SocketException('Connection refused');
        }
        final socket = _FakeHostKeySocket(
          fixture.socketCount == changedHostKeySocket
              ? _ed25519HostKeyBlob([2, 7, 1])
              : hostKeyBytes,
        );
        fixture.sockets.add(socket);
        return socket;
      },
      clientFactory:
          (
            socket, {
            required username,
            onVerifyHostKey,
            onPasswordRequest,
            onUserInfoRequest,
            identities,
            keepAliveInterval,
            requirePostQuantum = false,
          }) {
            final step = steps[fixture.clients.length];
            final client = MockSshClient();
            fixture.clients.add(client);
            when(client.close).thenAnswer((_) async {});
            when(() => client.authenticated).thenAnswer((_) async {
              final bytes = await (socket as HostKeySource).hostKeyBytes;
              final accepted = await onVerifyHostKey!(
                'ssh-ed25519',
                _hostKeyCallbackFingerprint(bytes),
              );
              if (!accepted) {
                return Future<void>.error(
                  SSHAuthAbortError(
                    'Connection closed before authentication',
                    SSHHostkeyError('Hostkey verification failed'),
                  ),
                );
              }
              await step(onPasswordRequest, onUserInfoRequest);
            });
            return client;
          },
    );
    return fixture;
  }
}

class _MockTelemetryService extends Mock implements TelemetryService {}

class _RecordingSessionTelemetry extends TelemetryService {
  _RecordingSessionTelemetry()
    : super(
        status: TelemetryServiceStatus.disabledByBuild,
        collectionEnabled: false,
        diagnosticsLogger: const NoopDiagnosticsLogger(),
      );

  final disconnectReasons = <String>[];

  @override
  Future<void> logTerminalSessionEnded({
    required Duration duration,
    required String disconnectCategory,
    required bool usedBackgroundService,
  }) async {
    disconnectReasons.add(disconnectCategory);
  }
}

class _MockSshService extends Mock implements SshService {}

class _MockRemoteForward extends Mock implements SSHRemoteForward {}

class _MockPortForwardRepository extends Mock
    implements PortForwardRepository {}

_MockPortForwardRepository _emptyPortForwardRepository() {
  final repository = _MockPortForwardRepository();
  when(() => repository.getByHostId(any())).thenAnswer((_) async => []);
  return repository;
}

class _AutomaticForwardTestSession extends SshSession {
  _AutomaticForwardTestSession({
    required super.connectionId,
    required super.hostId,
    required super.client,
    required super.config,
    required this.discoveries,
  });

  final List<Map<RemoteTcpListenerKey, RemoteTcpListener>?> discoveries;
  final List<
    ({String remoteHost, int remotePort, String proxyHost, bool isShellRelated})
  >
  starts = [];

  @override
  Duration get automaticPortForwardDiscoveryInterval => const Duration(days: 1);

  @override
  Future<bool> startAutomaticPortForwardWatcher({
    required int generation,
  }) async => false;

  @override
  Future<Map<RemoteTcpListenerKey, RemoteTcpListener>?>
  discoverRemoteListeningTcpListeners() async => discoveries.removeAt(0);

  @override
  Future<bool> startAutomaticLocalForward({
    required int portForwardId,
    required String remoteHost,
    required int remotePort,
    required String proxyHost,
    required bool isShellRelated,
  }) async {
    starts.add((
      remoteHost: remoteHost,
      remotePort: remotePort,
      proxyHost: proxyHost,
      isShellRelated: isShellRelated,
    ));
    return true;
  }
}

class _ConcurrentAutomaticForwardTestSession extends SshSession {
  _ConcurrentAutomaticForwardTestSession({
    required super.connectionId,
    required super.hostId,
    required super.client,
    required super.config,
    required this.snapshot,
  });

  final Map<RemoteTcpListenerKey, RemoteTcpListener> snapshot;
  final firstStartGate = Completer<void>();
  int startCount = 0;
  int discoveryCount = 0;

  @override
  Duration get automaticPortForwardDiscoveryInterval => const Duration(days: 1);

  @override
  Future<Map<RemoteTcpListenerKey, RemoteTcpListener>?>
  discoverRemoteListeningTcpListeners() async {
    discoveryCount++;
    return snapshot;
  }

  @override
  Future<bool> startAutomaticLocalForward({
    required int portForwardId,
    required String remoteHost,
    required int remotePort,
    required String proxyHost,
    required bool isShellRelated,
  }) async {
    startCount++;
    if (startCount == 1) {
      await firstStartGate.future;
    }
    return true;
  }
}

class _PendingBindAutomaticForwardSession extends SshSession {
  _PendingBindAutomaticForwardSession({required super.client})
    : super(
        connectionId: 7,
        hostId: 42,
        config: const SshConnectionConfig(
          hostname: 'dev.example.com',
          port: 22,
          username: 'tester',
        ),
      );

  final bindStarted = Completer<void>();
  final pendingBind = Completer<ServerSocket>();

  @override
  Future<bool> startAutomaticPortForwardWatcher({
    required int generation,
  }) async => false;

  @override
  Future<Map<RemoteTcpListenerKey, RemoteTcpListener>?>
  discoverRemoteListeningTcpListeners() async =>
      _listenerSnapshot([_remoteListener(3000)]);

  @override
  Future<ServerSocket> bindPortForwardServerSocket(
    Object host,
    int port, {
    bool v6Only = false,
  }) {
    bindStarted.complete();
    return pendingBind.future;
  }
}

RemoteTcpListener _remoteListener(
  int port, {
  String host = 'localhost',
  bool isShellRelated = false,
}) => (host: host, port: port, isShellRelated: isShellRelated);

Map<RemoteTcpListenerKey, RemoteTcpListener> _listenerSnapshot(
  Iterable<RemoteTcpListener> listeners,
) => {
  for (final listener in listeners)
    remoteTcpListenerKey(listener.host, listener.port): listener,
};

String _expectedLoginShellCommand(SshSession session) =>
    'exec env COLORTERM=truecolor TERM_PROGRAM=kitty KITTY_WINDOW_ID=1 '
    'FORCE_HYPERLINK=1 MONKEYSSH_SHELL_TOKEN=${session.shellLineageToken} '
    r"""/bin/sh -lc 'if [ -n "$SHELL" ]; then exec "$SHELL" -l; else exec /bin/sh; fi'""";

String _expectedMarkedCommand(SshSession session, String command) =>
    'env MONKEYSSH_SHELL_TOKEN=${session.shellLineageToken} '
    '/bin/sh -c '
    '${_quoteTestPosixShellArgument(r'if [ -n "$SHELL" ]; then exec "$SHELL" -c "$1"; else exec /bin/sh -c "$1"; fi')} '
    'sh ${_quoteTestPosixShellArgument(command)}';

String _quoteTestPosixShellArgument(String value) =>
    "'${value.replaceAll("'", "'\"'\"'")}'";

Host _automaticForwardHost({
  required bool enabled,
  int id = 42,
  String label = 'Dev Box',
  String? portProxyName,
}) => Host(
  id: id,
  label: label,
  hostname: 'dev.example.com',
  port: 22,
  username: 'tester',
  isFavorite: false,
  createdAt: DateTime(2026),
  updatedAt: DateTime(2026),
  autoConnectRequiresConfirmation: false,
  autoForwardPorts: enabled,
  portProxyName: portProxyName,
  sortOrder: 0,
  notifyAgentAttention: true,
  notifyAgentFinished: true,
  notifyWindowAlerts: true,
  notifyShellNotifications: true,
  pushWhenClosed: true,
  agentHandoff: false,
  agentOrchestrator: false,
  connectOnLaunch: false,
  requirePostQuantum: false,
);

Future<void> _waitUntil(bool Function() condition) async {
  for (var attempt = 0; attempt < 100; attempt++) {
    if (condition()) {
      return;
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  fail('Timed out waiting for condition');
}

void _stubSessionStreams(MockSessionWithChannel session, {String stdout = ''}) {
  when(() => session.stdout).thenAnswer(
    (_) => Stream<Uint8List>.fromIterable([
      Uint8List.fromList(utf8.encode(stdout)),
    ]),
  );
  when(() => session.stderr).thenAnswer((_) => const Stream.empty());
  when(() => session.done).thenAnswer((_) => Future<void>.value());
  when(session.close).thenAnswer((_) {});
}

class _FakeKittyClipboardPlatform implements KittyClipboardPlatform {
  final stored = <String, Uint8List>{};
  Future<Uint8List?>? pendingRead;

  @override
  Future<List<String>> availableTypes() async => stored.keys.toList();

  @override
  Future<Uint8List?> read(String mime) async {
    final pending = pendingRead;
    pendingRead = null;
    return pending ?? stored[mime];
  }

  @override
  Future<List<String>?> write(List<KittyClipboardEntry> entries) async {
    stored
      ..clear()
      ..addAll({for (final entry in entries) entry.mime: entry.data});
    return [for (final entry in entries) entry.mime];
  }

  @override
  Future<KittyClipboardPasteRead> readPasteSnapshot() async =>
      KittyClipboardPasteRead.snapshot(KittyClipboardSnapshot(stored));
}

class _FakeHostKeySocket implements SSHSocket, HostKeySource {
  _FakeHostKeySocket(this._hostKeyBytes);

  final Uint8List _hostKeyBytes;
  bool destroyed = false;
  int closeCalls = 0;
  final _streamController = StreamController<Uint8List>();
  final _sinkController = StreamController<List<int>>();

  @override
  Future<Uint8List> get hostKeyBytes async => _hostKeyBytes;

  @override
  Stream<Uint8List> get stream => _streamController.stream;

  @override
  StreamSink<List<int>> get sink => _sinkController.sink;

  @override
  Future<void> close() async {
    closeCalls++;
    unawaited(_streamController.close());
    unawaited(_sinkController.close());
  }

  @override
  Future<void> flush() async {}

  @override
  Future<void> get done async {}

  @override
  void destroy() {
    destroyed = true;
  }
}

class _DestroyTrackingSocket implements SSHSocket {
  _DestroyTrackingSocket(this._delegate);

  final SSHSocket _delegate;
  bool destroyed = false;

  @override
  Stream<Uint8List> get stream => _delegate.stream;

  @override
  StreamSink<List<int>> get sink => _delegate.sink;

  @override
  Future<void> close() => _delegate.close();

  @override
  Future<void> flush() => _delegate.flush();

  @override
  Future<void> get done => _delegate.done;

  @override
  void destroy() {
    destroyed = true;
    _delegate.destroy();
  }
}

class _FakeForwardHostKeySocket extends _FakeHostKeySocket
    implements SSHForwardChannel {
  _FakeForwardHostKeySocket(super.hostKeyBytes);
}

class _RecordingAutomaticForwardSession extends SshSession {
  _RecordingAutomaticForwardSession({
    required super.connectionId,
    required super.hostId,
    required super.client,
    required super.config,
    this.name = 'session',
    this.configurationLog,
    this.useRecordedTunnels = false,
    this.tunnelChanges,
  });

  final String name;
  final List<String>? configurationLog;
  final bool useRecordedTunnels;
  final Map<int, ActiveTunnelInfo> tunnels = {};
  final StreamController<void>? tunnelChanges;

  @override
  Stream<void> get portForwardChanges =>
      tunnelChanges?.stream ?? super.portForwardChanges;
  final List<
    ({
      bool enabled,
      String? proxyHost,
      Set<RemoteTcpListenerKey> excludedRemoteListeners,
      bool includeHostLevelListeners,
    })
  >
  automaticConfigurations = [];

  @override
  List<ActiveTunnelInfo> get activeTunnels =>
      useRecordedTunnels ? tunnels.values.toList() : super.activeTunnels;

  @override
  Future<void> configureAutomaticPortForwarding({
    required bool enabled,
    String? proxyHost,
    MonkeyMuxService? monkeyMux,
    Set<RemoteTcpListenerKey> excludedRemoteListeners = const {},
    Set<String> shellLineageTokens = const {},
    bool includeHostLevelListeners = true,
  }) async {
    configurationLog?.add('$name:$enabled');
    automaticConfigurations.add((
      enabled: enabled,
      proxyHost: proxyHost,
      excludedRemoteListeners: Set.unmodifiable(excludedRemoteListeners),
      includeHostLevelListeners: includeHostLevelListeners,
    ));
  }
}

class _FixedSessionsNotifier extends ActiveSessionsNotifier {
  _FixedSessionsNotifier(List<SshSession> sessions)
    : _sessions = {
        for (final session in sessions) session.connectionId: session,
      };

  final Map<int, SshSession> _sessions;

  @override
  Map<int, SshConnectionState> build() => {
    for (final id in _sessions.keys) id: SshConnectionState.connected,
  };

  @override
  SshSession? getSession(int connectionId) => _sessions[connectionId];
}

class _OwnershipActiveSessionsNotifier extends ActiveSessionsNotifier {
  _OwnershipActiveSessionsNotifier({
    required this.sessions,
    required this.connectionStates,
  });

  final List<SshSession> sessions;
  final Map<int, SshConnectionState> connectionStates;

  @override
  Map<int, SshConnectionState> build() => connectionStates;

  @override
  List<int> getConnectionsForHost(int hostId) => sessions
      .where((session) => session.hostId == hostId)
      .map((session) => session.connectionId)
      .toList(growable: false);

  @override
  SshSession? getSession(int connectionId) {
    for (final session in sessions) {
      if (session.connectionId == connectionId) {
        return session;
      }
    }
    return null;
  }

  @override
  SshConnectionState getState(int connectionId) =>
      connectionStates[connectionId] ?? SshConnectionState.disconnected;
}

/// Polls [condition] until it holds or [timeout] elapses.
Future<void> _waitForCondition(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition() && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

class _ThrowOnRepeatedCloseSink implements StreamSink<List<int>> {
  _ThrowOnRepeatedCloseSink(this._controller);

  final StreamController<List<int>> _controller;
  StreamSink<List<int>> get _delegate => _controller.sink;
  int addAttempts = 0;
  int addStreamAttempts = 0;
  int closeAttempts = 0;

  @override
  void add(List<int> data) {
    addAttempts++;
    _delegate.add(data);
  }

  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _delegate.addError(error, stackTrace);

  /// Forwards each chunk through [add]. Like SSHForwardChannel, a sink the
  /// channel closes ends the transfer instead of throwing at the producer.
  @override
  Future<void> addStream(Stream<List<int>> stream) {
    addStreamAttempts++;
    final transfer = Completer<void>();
    late final StreamSubscription<List<int>> subscription;
    subscription = stream.listen(
      (data) {
        if (!_controller.isClosed) {
          add(data);
          return;
        }
        unawaited(subscription.cancel());
        if (!transfer.isCompleted) transfer.complete();
      },
      onError: transfer.completeError,
      onDone: () {
        if (!transfer.isCompleted) transfer.complete();
      },
    );
    return transfer.future;
  }

  @override
  Future<void> close() {
    closeAttempts++;
    if (closeAttempts > 1) {
      throw StateError('Sink already closed');
    }
    return _delegate.close();
  }

  @override
  Future<void> get done => _delegate.done;
}

class _SingleCloseForwardChannel implements SSHForwardChannel {
  _SingleCloseForwardChannel() {
    sink = _ThrowOnRepeatedCloseSink(_sinkController);
  }

  final _streamController = StreamController<Uint8List>();
  final _sinkController = StreamController<List<int>>.broadcast();
  int destroyCalls = 0;
  int flushCalls = 0;

  @override
  // ignore: close_sinks
  late final _ThrowOnRepeatedCloseSink sink;

  @override
  Stream<Uint8List> get stream => _streamController.stream;

  Future<void> closeIncoming() => _streamController.close();

  @override
  Future<void> close() async {
    if (!_streamController.isClosed) {
      await _streamController.close();
    }
    if (!_sinkController.isClosed) {
      await _sinkController.close();
    }
  }

  @override
  Future<void> flush() async {
    flushCalls++;
  }

  @override
  Future<void> get done async {}

  @override
  void destroy() {
    destroyCalls++;
    if (!_streamController.isClosed) {
      unawaited(_streamController.close());
    }
  }
}

/// Socket fake for relay tests. [incoming] feeds the relay, [pulledBytes]
/// counts what it has read, and a pending [flushGate] models a client that
/// stopped reading.
class _PipeSocket extends Stream<Uint8List> implements Socket {
  // ignore: close_sinks, each test closes it when the client should hit EOF.
  final incoming = StreamController<Uint8List>();
  final _done = Completer<void>();
  Completer<void>? flushGate;
  int pulledBytes = 0;
  int flushes = 0;
  int addStreamCalls = 0;
  int writtenChunks = 0;
  final List<int> writtenBytes = <int>[];
  bool? tcpNoDelay;
  bool destroyed = false;

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => incoming.stream
      .map((chunk) {
        pulledBytes += chunk.length;
        return chunk;
      })
      .listen(
        onData,
        onError: onError,
        onDone: onDone,
        cancelOnError: cancelOnError,
      );

  @override
  bool setOption(SocketOption option, bool enabled) {
    if (option == SocketOption.tcpNoDelay) {
      tcpNoDelay = enabled;
    }
    return true;
  }

  @override
  void add(List<int> data) {
    writtenChunks++;
    writtenBytes.addAll(data);
  }

  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    addStreamCalls++;
    await for (final chunk in stream) {
      writtenChunks++;
      writtenBytes.addAll(chunk);
      if (flushGate != null) {
        await flushGate!.future;
      }
    }
  }

  @override
  Future<void> flush() {
    flushes++;
    return flushGate?.future ?? Future<void>.value();
  }

  @override
  Future<void> close() async {
    await flush();
    if (!_done.isCompleted) _done.complete();
  }

  @override
  Future<void> get done => _done.future;

  @override
  void destroy() {
    destroyed = true;
    if (!_done.isCompleted) _done.complete();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _CancellableConnectSshService extends SshService {
  _CancellableConnectSshService({this.expectedAttempts = 1, this.settle});

  final int expectedAttempts;

  /// Holds a cancelled attempt open until it completes.
  final Completer<void>? settle;
  final Completer<void> connectStarted = Completer<void>();
  final Completer<void> allAttemptsStarted = Completer<void>();
  final List<SshConnectionCancellationToken> receivedTokens = [];

  SshConnectionCancellationToken? get receivedToken =>
      receivedTokens.isEmpty ? null : receivedTokens.last;

  @override
  Future<SshConnectionResult> connectToHost(
    int hostId, {
    ConnectionProgressCallback? onProgress,
    bool useHostThemeOverrides = true,
    SshConnectionCancellationToken? cancellationToken,
  }) async {
    receivedTokens.add(cancellationToken!);
    if (!connectStarted.isCompleted) {
      connectStarted.complete();
    }
    if (receivedTokens.length >= expectedAttempts &&
        !allAttemptsStarted.isCompleted) {
      allAttemptsStarted.complete();
    }
    onProgress?.call(
      const ConnectionProgressUpdate(
        state: SshConnectionState.connecting,
        message: 'Opening network connection…',
      ),
    );
    await cancellationToken.cancelled;
    await settle?.future;
    return const SshConnectionResult.userCancelled();
  }
}

class _EnabledTerminalNotificationsNotifier
    extends TerminalNotificationsNotifier {
  @override
  bool build() => true;

  bool get debugEnabled => state;

  set debugEnabled(bool enabled) => state = enabled;
}

class _DelayedTerminalNotificationService extends LocalNotificationService {
  final showStarted = Completer<void>();
  final releaseShow = Completer<void>();
  final calls = <String>[];
  TerminalNotificationPayload? lastPayload;
  String? lastTitle;
  String? lastSubtitle;
  bool throwOnShow = false;
  bool throwOnClear = false;

  @override
  Future<bool> showTerminalNotification({
    required int notificationId,
    required String title,
    required String body,
    required TerminalNotificationPayload payload,
    String? subtitle,
    TerminalNotificationUrgency urgency = TerminalNotificationUrgency.normal,
    TerminalNotificationSound sound = TerminalNotificationSound.silent,
    Duration? timeout,
  }) async {
    lastPayload = payload;
    lastTitle = title;
    lastSubtitle = subtitle;
    calls.add('show-start:$notificationId');
    if (!showStarted.isCompleted) showStarted.complete();
    if (throwOnShow) throw StateError('show failed');
    await releaseShow.future;
    calls.add('show-finish:$notificationId');
    return true;
  }

  @override
  Future<void> clearTerminalNotification(int notificationId) async {
    calls.add('clear:$notificationId');
    if (throwOnClear) throw StateError('clear failed');
  }
}

class _FakeActiveSessionsSshService extends SshService {
  _FakeActiveSessionsSshService({
    this.connectGate,
    this.useRecordedTunnels = false,
    this.tunnelChanges,
  });

  final bool useRecordedTunnels;
  final StreamController<void>? tunnelChanges;

  final Map<int, SshSession> _sessions = {};
  final Map<int, Completer<void>> _clientDoneCompleters = {};
  final Completer<void> connectStarted = Completer<void>();
  final Completer<void>? connectGate;
  int _nextConnectionId = 1;
  Completer<void>? disconnectGate;

  @override
  Map<int, SshSession> get sessions => Map.unmodifiable(_sessions);

  @override
  Iterable<SshSession> get allSessions => _sessions.values;

  @override
  Future<SshConnectionResult> connectToHost(
    int hostId, {
    ConnectionProgressCallback? onProgress,
    bool useHostThemeOverrides = true,
    SshConnectionCancellationToken? cancellationToken,
  }) async {
    if (!connectStarted.isCompleted) {
      connectStarted.complete();
    }
    await connectGate?.future;
    final connectionId = _nextConnectionId++;
    final client = MockSshClient();
    final clientDoneCompleter = Completer<void>();
    _clientDoneCompleters[connectionId] = clientDoneCompleter;
    when(() => client.done).thenAnswer((_) => clientDoneCompleter.future);
    final session = _RecordingAutomaticForwardSession(
      connectionId: connectionId,
      hostId: hostId,
      useRecordedTunnels: useRecordedTunnels,
      tunnelChanges: tunnelChanges,
      client: client,
      config: SshConnectionConfig(
        hostname: 'host-$hostId.example.com',
        port: 22,
        username: 'tester',
      ),
    );
    _sessions[connectionId] = session;
    return SshConnectionResult(success: true, connectionId: connectionId);
  }

  @override
  Future<void> disconnect(int connectionId) async {
    _sessions.remove(connectionId);
    _clientDoneCompleters.remove(connectionId);
    await disconnectGate?.future;
  }

  @override
  Future<void> disconnectAll() async {
    _sessions.clear();
    _clientDoneCompleters.clear();
    await disconnectGate?.future;
  }

  @override
  SshSession? getSession(int connectionId) => _sessions[connectionId];

  MockSshClient clientFor(int connectionId) =>
      _sessions[connectionId]!.client as MockSshClient;

  void completeConnection(int connectionId) {
    final completer = _clientDoneCompleters[connectionId];
    if (completer != null && !completer.isCompleted) {
      completer.complete();
    }
  }
}

String _structurallyValidInvalidEncryptedSecret() {
  final envelope = {
    'n': base64Url.encode(List<int>.filled(12, 1)),
    'c': base64Url.encode([1, 2, 3]),
    'm': base64Url.encode(List<int>.filled(16, 2)),
  };
  return 'ENCv1:${base64Url.encode(utf8.encode(jsonEncode(envelope)))}';
}

SshSession _testSession(
  SSHClient client, {
  int connectionId = 1,
  int hostId = 42,
  String hostname = 'host.example.com',
  String username = 'tester',
}) => SshSession(
  connectionId: connectionId,
  hostId: hostId,
  client: client,
  config: SshConnectionConfig(hostname: hostname, port: 22, username: username),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  registerFallbackValue(const SSHPtyConfig());
  registerFallbackValue(Uint8List(0));
  registerFallbackValue(Duration.zero);

  group('automatic port forwarding', () {
    test('close cancels a pending automatic-forward bind', () async {
      final client = MockSshClient();
      when(client.close).thenAnswer((_) async {});
      final session = _PendingBindAutomaticForwardSession(client: client);
      final configured = session.configureAutomaticPortForwarding(
        enabled: true,
        proxyHost: 'dev-box.localhost',
      );
      await session.bindStarted.future;

      await session.close().timeout(const Duration(seconds: 1));
      await configured;
      expect(session.pendingBind.isCompleted, isFalse);
      expect(session.activeTunnels, isEmpty);
      expect(session.automaticForwardedRemoteListeners, isEmpty);
      session.pendingBind.completeError(
        const SocketException('Bind cancelled'),
      );
      await pumpEventQueue();
      verify(client.close).called(1);
    });

    test('parses listener output from supported remote tools', () {
      const output = '''
__monkeyssh_shell_descendant_pids__:42,43
LISTEN 0 4096 127.0.0.2:3000 0.0.0.0:* users:(("node",pid=42,fd=9))
LISTEN 0 4096 127.0.0.1:3000 0.0.0.0:* users:(("vite",pid=43,fd=10))
tcp4 0 0 127.0.0.1.8080 *.* LISTEN
LISTEN 0 4096 192.168.1.20:9090 0.0.0.0:*
LISTEN 0 4096 127.0.0.53%lo:53 0.0.0.0:*
tcp6 0 0 *.4300 *.* LISTEN
p43
tIPv6
n*:5173
4200
LISTEN ::1:4201
''';

      expect(parseRemoteListeningTcpListeners(output), {
        remoteTcpListenerKey('127.0.0.2', 3000): (
          host: '127.0.0.2',
          port: 3000,
          isShellRelated: true,
        ),
        remoteTcpListenerKey('127.0.0.1', 3000): (
          host: '127.0.0.1',
          port: 3000,
          isShellRelated: true,
        ),
        remoteTcpListenerKey('127.0.0.1', 8080): (
          host: '127.0.0.1',
          port: 8080,
          isShellRelated: false,
        ),
        remoteTcpListenerKey('::1', 5173): (
          host: '::1',
          port: 5173,
          isShellRelated: true,
        ),
        remoteTcpListenerKey('localhost', 4200): (
          host: 'localhost',
          port: 4200,
          isShellRelated: false,
        ),
        remoteTcpListenerKey('::1', 4201): (
          host: '::1',
          port: 4201,
          isShellRelated: false,
        ),
        remoteTcpListenerKey('::1', 4300): (
          host: '::1',
          port: 4300,
          isShellRelated: false,
        ),
        remoteTcpListenerKey('127.0.0.53', 53): (
          host: '127.0.0.53',
          port: 53,
          isShellRelated: false,
        ),
      });
    });

    test('localhost saved targets exclude both loopback families', () {
      expect(remoteTcpListenerExclusionKeys('localhost', 3000), {
        remoteTcpListenerKey('127.0.0.1', 3000),
        remoteTcpListenerKey('::1', 3000),
      });
      expect(remoteTcpListenerExclusionKeys('127.0.0.2', 3000), {
        remoteTcpListenerKey('127.0.0.2', 3000),
      });
    });

    test('listener identities ignore zones and map wildcard binds', () {
      expect(
        remoteTcpListenerKey('[::1%lo0]', 80),
        remoteTcpListenerKey('::1', 80),
      );
      expect(remoteTcpListenerKey('[::1]%lo', 80).host, '::1');
      expect(remoteTcpListenerKey('0.0.0.0', 80).host, '127.0.0.1');
      expect(remoteTcpListenerKey('[::]', 80).host, '::1');
      expect(remoteTcpListenerExclusionKeys('localhost%lo0', 3000), {
        remoteTcpListenerKey('127.0.0.1', 3000),
        remoteTcpListenerKey('::1', 3000),
      });
      expect(remoteTcpListenerExclusionKeys('0.0.0.0', 3000), {
        remoteTcpListenerKey('127.0.0.1', 3000),
      });
      // A device-scoped loopback listener is still loopback; a device-scoped
      // wildcard bind is not reachable through loopback.
      expect(
        parseRemoteListeningTcpListeners('''
LISTEN 0 4096 [::1]%lo:631 [::]:*
LISTEN 0 4096 0.0.0.0%eth0:8443 0.0.0.0:*
LISTEN 0 4096 0.0.0.0:8000 0.0.0.0:*
''').keys,
        {
          remoteTcpListenerKey('::1', 631),
          remoteTcpListenerKey('127.0.0.1', 8000),
        },
      );
    });

    test('builds a valid persistent POSIX watcher command', () async {
      final session = _testSession(
        MockSshClient(),
        connectionId: 7,
        hostname: 'dev.example.com',
      );

      final command = session.buildAutomaticPortForwardWatcherCommand();
      if (!Platform.isWindows) {
        final syntaxCheck = await Process.run('/bin/sh', ['-n', '-c', command]);
        expect(syntaxCheck.exitCode, 0, reason: '${syntaxCheck.stderr}');
      }
      expect(command, startsWith('/bin/sh -c '));
      expect(command, contains('sleep 0.5'));
      expect(command, contains('cat >/dev/null'));
      expect(command, contains(r'kill -TERM "$$"'));
      expect(command, contains('watcher_guard'));
      expect(command, contains(_automaticPortWatcherSnapshotBeginMarker));
      expect(command, contains(_automaticPortWatcherSnapshotEndMarker));
      expect(command, contains('*$_automaticPortDiscoveryUnavailableMarker*)'));
    });

    test('builds a streaming Windows watcher command', () {
      final client = MockSshClient();
      when(() => client.remoteVersion)
          .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
      final session = _testSession(
        client,
        connectionId: 7,
        hostname: 'dev.example.com',
      );

      final script = decodeEncodedPowerShell(
        session.buildAutomaticPortForwardWatcherCommand(),
      );

      expect(script, isNot(contains('Start-Sleep -Milliseconds 500')));
      expect(script, contains(_automaticPortWatcherSnapshotBeginMarker));
      expect(script, contains(_automaticPortWatcherSnapshotEndMarker));
      expect(script, contains(r'$__flStream.Flush()'));
      expect(script, contains(r'$__flBuf=[byte[]]::new(2)'));
      expect(script, contains(r'OpenStandardInput().ReadAsync($__flBuf,0,1)'));
      expect(script, contains(r'if($__flEnded.Wait(500)){break}'));
      // Every poll of the WMI-backed cmdlet loads the host's WMI service.
      expect(script, isNot(contains('Get-NetTCPConnection')));
      expect(script, contains('GetActiveTcpListeners()'));
    });

    test('keeps shell lineage stable across reconnect connection IDs', () {
      const config = SshConnectionConfig(
        hostname: 'dev.example.com',
        port: 22,
        username: 'tester',
      );
      final first = SshSession(
        connectionId: 1,
        hostId: 42,
        client: MockSshClient(),
        config: config,
      );
      final reconnected = SshSession(
        connectionId: 99,
        hostId: 42,
        client: MockSshClient(),
        config: config,
      );
      final differentHost = _testSession(
        MockSshClient(),
        hostId: 43,
        hostname: 'other.example.com',
      );

      expect(reconnected.shellLineageToken, first.shellLineageToken);
      expect(differentHost.shellLineageToken, isNot(first.shellLineageToken));
    });

    for (final windows in [false, true]) {
      test(
        'fallback port snapshots reuse the MonkeyMux workspace (Windows: $windows)',
        () async {
          final client = MockSshClient();
          when(() => client.remoteVersion).thenReturn(
            windows ? 'SSH-2.0-OpenSSH_for_Windows_9.5' : 'SSH-2.0-OpenSSH_9.9',
          );
          when(() => client.execute(any(), pty: any(named: 'pty')))
              .thenThrow(Exception('watcher unavailable'));
          final session = _testSession(client)
            ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
            ..remoteMuxSessionName = 'work';
          final mux = MockMonkeyMuxService();
          const done = '__monkeyssh_port_discovery_done__\n';
          var snapshot = done;
          var exitCode = 0;
          when(
            () => mux.runClientCommand(
              session,
              'work',
              any(),
              priority: SshExecPriority.low,
            ),
          ).thenAnswer(
            (_) async => TerminalClientCommandResult(
              output: snapshot,
              exitCode: exitCode,
            ),
          );
          await session.configureAutomaticPortForwarding(
            enabled: true,
            proxyHost: 'test.localhost',
            monkeyMux: mux,
          );
          addTearDown(
            () => session.configureAutomaticPortForwarding(enabled: false),
          );

          snapshot = 'LISTEN 127.0.0.1:3456\n${done}LISTEN 127.0.0.1:9999\n';
          expect((await session.discoverRemoteListeningTcpListeners())!.keys, [
            remoteTcpListenerKey('127.0.0.1', 3456),
          ]);
          snapshot = 'LISTEN 127.0.0.1:3456\n';
          await expectLater(
            session.discoverRemoteListeningTcpListeners(),
            throwsStateError,
          );
          snapshot = '__monkeyssh_port_discovery_unavailable__\n$done';
          expect(await session.discoverRemoteListeningTcpListeners(), isNull);
          exitCode = 1;
          await expectLater(
            session.discoverRemoteListeningTcpListeners(),
            throwsStateError,
          );
          // Only the initial streaming watcher needs a separate SSH channel.
          verify(() => client.execute(any(), pty: any(named: 'pty'))).called(1);
          verify(
            () => mux.runClientCommand(
              session,
              'work',
              any(),
              priority: SshExecPriority.low,
            ),
          ).called(5);
        },
      );
    }

    test('rejects listener scans that end without a completion marker', () {
      final client = MockSshClient();
      final execSession = MockSessionWithChannel();
      _stubSessionStreams(
        execSession,
        stdout: 'LISTEN 0 4096 127.0.0.1:3000 0.0.0.0:*\n',
      );
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async => execSession);
      final session = _testSession(
        client,
        hostId: 7,
        hostname: 'dev.example.com',
      );

      expect(
        session.discoverRemoteListeningTcpListeners(),
        throwsA(isA<StateError>()),
      );
    });

    test('probes listener PIDs for connected-shell lineage', () async {
      final client = MockSshClient();
      final execSession = MockSessionWithChannel();
      _stubSessionStreams(
        execSession,
        stdout: '__monkeyssh_port_discovery_done__\n',
      );
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async => execSession);
      final session = _testSession(
        client,
        connectionId: 7,
        hostname: 'dev.example.com',
      );
      await session.updateAutomaticPortForwardProcessRoots({7300});

      await session.discoverRemoteListeningTcpListeners();

      final command =
          verify(() => client.execute(captureAny(), pty: any(named: 'pty')))
                  .captured
                  .single
              as String;
      expect(command, startsWith('/bin/sh -c '));
      expect(command, contains('MONKEYSSH_SHELL_TOKEN'));
      expect(command, contains(session.shellLineageToken));
      expect(command, contains('root_pids='));
      expect(command, contains('7300'));
      expect(command, contains('ps eww -axo pid=,command='));
      expect(command, contains('ps -eo pid=,ppid='));
      expect(command, contains(r'*",$ppid,"*'));
      expect(command, contains('ss -H -ltnp'));
      expect(command, contains('lsof -nP -iTCP -sTCP:LISTEN -Fpfnt'));
      expect(
        command.indexOf('lsof -nP'),
        lessThan(command.indexOf('netstat -an')),
      );
      expect(command, contains(r'if [ "$lsof_status" -gt 1 ]'));
    });

    test(
      'keeps mux process roots while automatic forwarding is disabled',
      () async {
        final session = _testSession(
          MockSshClient(),
          connectionId: 7,
          hostname: 'dev.example.com',
        );

        await session.updateAutomaticPortForwardProcessRoots({7300});
        await session.configureAutomaticPortForwarding(enabled: false);

        expect(
          session.buildAutomaticPortForwardWatcherCommand(),
          contains('7300'),
        );
      },
    );

    test(
      'adds new listeners and removes ports after two missed scans',
      () async {
        final session = _AutomaticForwardTestSession(
          connectionId: 1,
          hostId: 7,
          client: MockSshClient(),
          config: const SshConnectionConfig(
            hostname: 'dev.example.com',
            port: 2222,
            username: 'tester',
          ),
          discoveries: [
            _listenerSnapshot([
              _remoteListener(22),
              _remoteListener(2222),
              _remoteListener(3000, host: '127.0.0.2', isShellRelated: true),
            ]),
            _listenerSnapshot([_remoteListener(3000), _remoteListener(4000)]),
            _listenerSnapshot([_remoteListener(4000)]),
            _listenerSnapshot([_remoteListener(4000)]),
            _listenerSnapshot([_remoteListener(3000), _remoteListener(4000)]),
          ],
        );

        await session.configureAutomaticPortForwarding(
          enabled: true,
          proxyHost: 'dev-box.localhost',
        );
        expect(session.automaticForwardedRemotePorts, {3000});
        expect(session.starts, [
          (
            remoteHost: '127.0.0.2',
            remotePort: 3000,
            proxyHost: 'dev-box.localhost',
            isShellRelated: true,
          ),
        ]);

        await session.refreshAutomaticPortForwards();
        expect(session.automaticForwardedRemotePorts, {3000, 4000});
        await session.refreshAutomaticPortForwards();
        expect(session.automaticForwardedRemotePorts, {3000, 4000});
        await session.refreshAutomaticPortForwards();
        expect(session.automaticForwardedRemotePorts, {4000});

        await session.configureAutomaticPortForwarding(
          enabled: true,
          proxyHost: 'dev-box.localhost',
          excludedRemoteListeners: {remoteTcpListenerKey('localhost', 4000)},
        );
        expect(session.automaticForwardedRemotePorts, {3000});

        await session.configureAutomaticPortForwarding(enabled: false);
        expect(session.automaticForwardedRemotePorts, isEmpty);
      },
    );

    test('does not automatically forward an active reverse listener', () async {
      final client = MockSshClient();
      final remoteForward = _MockRemoteForward();
      when(() => remoteForward.host).thenReturn('127.0.0.1');
      when(() => remoteForward.port).thenReturn(41002);
      when(() => remoteForward.connections)
          .thenAnswer((_) => const Stream<SSHForwardChannel>.empty());
      when(remoteForward.close).thenReturn(null);
      when(() => client.forwardRemote(host: '127.0.0.1', port: 0))
          .thenAnswer((_) async => remoteForward);

      final session = _AutomaticForwardTestSession(
        connectionId: 1,
        hostId: 7,
        client: client,
        config: const SshConnectionConfig(
          hostname: 'dev.example.com',
          port: 22,
          username: 'tester',
        ),
        discoveries: [
          _listenerSnapshot([
            _remoteListener(41002),
            _remoteListener(3000, host: '127.0.0.2'),
          ]),
        ],
      );
      addTearDown(session.stopAllForwards);

      expect(
        await session.startRemoteForward(
          portForwardId: -2147483002,
          remoteHost: '127.0.0.1',
          remotePort: 0,
          localHost: '192.0.2.10',
          localPort: 37123,
        ),
        isTrue,
      );

      await session.configureAutomaticPortForwarding(
        enabled: true,
        proxyHost: 'dev-box.localhost',
      );

      // The reverse forward's own listener lives on the SSH host; forwarding it
      // back to this device would loop the tunnel onto itself.
      expect(session.automaticForwardedRemotePorts, {3000});
      expect(
        session.starts.map((start) => start.remotePort),
        isNot(contains(41002)),
      );
    });

    test('binds detected ports under the host proxy domain', () async {
      final session = _testSession(
        MockSshClient(),
        hostId: 7,
        hostname: 'dev.example.com',
      );
      addTearDown(session.stopAllForwards);

      expect(
        await session.startAutomaticLocalForward(
          portForwardId: -3000,
          remoteHost: '127.0.0.2',
          remotePort: 3000,
          proxyHost: 'dev-box.localhost',
          isShellRelated: true,
        ),
        isTrue,
      );

      final tunnel = session.activeTunnels.single;
      expect(tunnel.isAutomatic, isTrue);
      expect(tunnel.localHost, InternetAddress.loopbackIPv4.address);
      expect(tunnel.localPort, greaterThan(0));
      expect(tunnel.browserHost, 'dev-box.localhost');
      expect(tunnel.browserPort, tunnel.localPort);
      final expectedFallbackHost = portForwardBrowserFallbackHostForHostId(7);
      expect(tunnel.browserFallbackHost, anyOf(isNull, expectedFallbackHost));
      if (Platform.isLinux) {
        expect(tunnel.browserFallbackHost, expectedFallbackHost);
      }
      expect(tunnel.remoteHost, '127.0.0.2');
      expect(tunnel.remotePort, 3000);
      expect(tunnel.isShellRelated, isTrue);
    });

    test(
      'keeps an automatic tunnel when a saved replacement cannot bind',
      () async {
        final session = _testSession(
          MockSshClient(),
          hostId: 7,
          hostname: 'dev.example.com',
        );
        final occupiedSocket = await ServerSocket.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        addTearDown(() async {
          await occupiedSocket.close();
          await session.stopAllForwards();
        });

        expect(
          await session.startAutomaticLocalForward(
            portForwardId: -3000,
            remoteHost: '127.0.0.1',
            remotePort: 3000,
            proxyHost: 'dev-box.localhost',
            isShellRelated: true,
          ),
          isTrue,
        );

        expect(
          await session.startLocalForward(
            portForwardId: 1,
            localHost: InternetAddress.loopbackIPv4.address,
            localPort: occupiedSocket.port,
            remoteHost: '127.0.0.1',
            remotePort: 3000,
          ),
          isFalse,
        );
        expect(session.activeTunnels, hasLength(1));
        expect(session.activeTunnels.single.isAutomatic, isTrue);
        expect(session.activeTunnels.single.remotePort, 3000);
      },
    );

    test('stops polling when the remote has no discovery tool', () async {
      final session = _AutomaticForwardTestSession(
        connectionId: 1,
        hostId: 7,
        client: MockSshClient(),
        config: const SshConnectionConfig(
          hostname: 'dev.example.com',
          port: 22,
          username: 'tester',
        ),
        discoveries: [null],
      );

      await session.configureAutomaticPortForwarding(
        enabled: true,
        proxyHost: 'dev-box.localhost',
      );

      expect(session.automaticPortForwardDiscoveryActive, isFalse);
      expect(session.automaticForwardedRemotePorts, isEmpty);
    });

    test('clears stale tunnels when discovery becomes unsupported', () async {
      final session = _AutomaticForwardTestSession(
        connectionId: 1,
        hostId: 7,
        client: MockSshClient(),
        config: const SshConnectionConfig(
          hostname: 'dev.example.com',
          port: 22,
          username: 'tester',
        ),
        discoveries: [
          _listenerSnapshot([_remoteListener(3000)]),
          null,
        ],
      );

      await session.configureAutomaticPortForwarding(
        enabled: true,
        proxyHost: 'dev-box.localhost',
      );
      expect(session.automaticForwardedRemotePorts, {3000});

      await session.refreshAutomaticPortForwards();

      expect(session.automaticForwardedRemotePorts, isEmpty);
      expect(session.automaticPortForwardDiscoveryActive, isFalse);
    });

    test('keeps shared Docker-style listeners on the endpoint owner', () async {
      final snapshot = _listenerSnapshot([
        _remoteListener(3000, isShellRelated: true),
        _remoteListener(5432),
      ]);
      final session = _AutomaticForwardTestSession(
        connectionId: 1,
        hostId: 7,
        client: MockSshClient(),
        config: const SshConnectionConfig(
          hostname: 'dev.example.com',
          port: 22,
          username: 'tester',
        ),
        discoveries: [snapshot, snapshot],
      );

      await session.configureAutomaticPortForwarding(
        enabled: true,
        proxyHost: 'dev-box.localhost',
        includeHostLevelListeners: false,
      );
      expect(session.automaticForwardedRemotePorts, {3000});

      await session.configureAutomaticPortForwarding(
        enabled: true,
        proxyHost: 'dev-box.localhost',
      );
      expect(session.automaticForwardedRemotePorts, {3000, 5432});
    });

    test(
      'streams changed listener snapshots over one watcher channel',
      () async {
        final client = MockSshClient();
        final watcher = MockSessionWithChannel();
        final stdout = StreamController<Uint8List>();
        final done = Completer<void>();
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async => watcher);
        when(() => watcher.stdout).thenAnswer((_) => stdout.stream);
        when(() => watcher.stderr).thenAnswer((_) => const Stream.empty());
        when(() => watcher.done).thenAnswer((_) => done.future);
        when(watcher.close).thenAnswer((_) {});
        final session = _testSession(
          client,
          connectionId: 7,
          hostname: 'dev.example.com',
        );
        addTearDown(() async {
          await session.configureAutomaticPortForwarding(enabled: false);
          if (!stdout.isClosed) {
            await stdout.close();
          }
          if (!done.isCompleted) {
            done.complete();
          }
        });

        final configured = session.configureAutomaticPortForwarding(
          enabled: true,
          proxyHost: 'dev-box.localhost',
        );
        await untilCalled(() => client.execute(any(), pty: any(named: 'pty')));
        final watcherCommand =
            verify(() => client.execute(captureAny(), pty: any(named: 'pty')))
                    .captured
                    .single
                as String;
        expect(watcherCommand, contains('while :; do'));
        expect(watcherCommand, contains('sleep 0.5'));
        expect(watcherCommand, contains('previous_set'));

        stdout.add(
          Uint8List.fromList(
            utf8.encode(
              '$_automaticPortWatcherSnapshotBeginMarker\n'
              'LISTEN 127.0.0.1:3000\n'
              'LISTEN 127.0.0.2:3000\n'
              '$_automaticPortWatcherSnapshotEndMarker\n',
            ),
          ),
        );
        await configured;
        await _waitUntil(
          () => session.automaticForwardedRemoteListeners.length == 2,
        );

        expect(session.automaticPortForwardWatcherActive, isTrue);
        expect(session.automaticPortForwardDiscoveryActive, isFalse);
        expect(session.automaticForwardedRemotePorts, {3000});
        expect(session.automaticForwardedRemoteListeners, {
          remoteTcpListenerKey('127.0.0.1', 3000),
          remoteTcpListenerKey('127.0.0.2', 3000),
        });
        expect(
          session.activeTunnels
              .where((tunnel) => tunnel.isAutomatic)
              .map((tunnel) => tunnel.browserHost)
              .toSet(),
          {'dev-box.localhost'},
        );

        stdout.add(
          Uint8List.fromList(
            utf8.encode(
              '$_automaticPortWatcherSnapshotBeginMarker\n'
              'LISTEN 127.0.0.1:4000\n'
              '$_automaticPortWatcherSnapshotEndMarker\n',
            ),
          ),
        );
        await _waitUntil(
          () =>
              session.automaticForwardedRemotePorts.length == 1 &&
              session.automaticForwardedRemotePorts.contains(4000),
        );

        expect(session.automaticForwardedRemotePorts, {4000});
        verifyNever(() => client.execute(any(), pty: any(named: 'pty')));

        // The watcher ignores EOF (done never completes), so shutdown must
        // destroy the channel after its grace instead of leaving it open.
        await session.configureAutomaticPortForwarding(enabled: false);
        await untilCalled(watcher.channel.destroy);
        verify(watcher.close).called(1);
      },
    );

    testWidgets('bounds a watcher channel open that never answers', (
      tester,
    ) async {
      final client = MockSshClient();
      final opening = Completer<SSHSession>();
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) => opening.future);
      final session = _testSession(client);

      final started = session.startAutomaticPortForwardWatcher(generation: 0);
      await tester.pump(const Duration(seconds: 11));
      expect(await started, isFalse);

      final late = MockSessionWithChannel();
      opening.complete(late);
      await tester.pump();
      verify(late.channel.destroy).called(1);
      verifyNever(() => late.stdout);
    });

    testWidgets('bounds watcher starts while process roots keep changing', (
      tester,
    ) async {
      final client = MockSshClient();
      final session = _testSession(client);
      var opens = 0;
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async {
            opens++;
            await Future<void>.delayed(const Duration(seconds: 3));
            await session.updateAutomaticPortForwardProcessRoots({opens});
            final watcher = MockSessionWithChannel();
            when(() => watcher.done).thenAnswer((_) async {});
            return watcher;
          });

      bool? started;
      unawaited(
        session
            .startAutomaticPortForwardWatcher(generation: 0)
            .then((value) => started = value),
      );
      await tester.pump(const Duration(seconds: 3));
      await tester.pump(const Duration(seconds: 3));
      expect(opens, 3);
      expect(started, isNull);
      await tester.pump(const Duration(seconds: 3));
      await tester.pump(const Duration(seconds: 3));
      expect(started, isFalse);
      expect(opens, 4);
    });

    test(
      'reapplies the watcher snapshot when only exclusions change',
      () async {
        final client = MockSshClient();
        final watcher = MockSessionWithChannel();
        final stdout = StreamController<Uint8List>();
        final done = Completer<void>();
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async => watcher);
        when(() => watcher.stdout).thenAnswer((_) => stdout.stream);
        when(() => watcher.stderr).thenAnswer((_) => const Stream.empty());
        when(() => watcher.done).thenAnswer((_) => done.future);
        when(watcher.close).thenAnswer((_) {});
        final session = _testSession(
          client,
          connectionId: 7,
          hostname: 'dev.example.com',
        );
        addTearDown(() async {
          await session.configureAutomaticPortForwarding(enabled: false);
          if (!stdout.isClosed) {
            await stdout.close();
          }
          if (!done.isCompleted) {
            done.complete();
          }
        });

        final configured = session.configureAutomaticPortForwarding(
          enabled: true,
          proxyHost: 'dev-box.localhost',
        );
        await untilCalled(() => client.execute(any(), pty: any(named: 'pty')));
        stdout.add(
          Uint8List.fromList(
            utf8.encode(
              '$_automaticPortWatcherSnapshotBeginMarker\n'
              'LISTEN 127.0.0.1:3000\n'
              'LISTEN 127.0.0.2:3000\n'
              '$_automaticPortWatcherSnapshotEndMarker\n',
            ),
          ),
        );
        await configured;
        await _waitUntil(
          () => session.automaticForwardedRemoteListeners.length == 2,
        );

        await session.configureAutomaticPortForwarding(
          enabled: true,
          proxyHost: 'dev-box.localhost',
          excludedRemoteListeners: {remoteTcpListenerKey('127.0.0.2', 3000)},
        );

        expect(session.automaticForwardedRemoteListeners, {
          remoteTcpListenerKey('127.0.0.1', 3000),
        });
        expect(session.automaticPortForwardWatcherActive, isTrue);
        verify(() => client.execute(any(), pty: any(named: 'pty'))).called(1);
      },
    );

    test('serializes watcher and fallback polling reconciliation', () async {
      final client = MockSshClient();
      final watcher = MockSessionWithChannel();
      final stdout = StreamController<Uint8List>();
      final done = Completer<void>();
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async => watcher);
      when(() => watcher.stdout).thenAnswer((_) => stdout.stream);
      when(() => watcher.stderr).thenAnswer((_) => const Stream.empty());
      when(() => watcher.done).thenAnswer((_) => done.future);
      when(watcher.close).thenAnswer((_) {});
      final snapshot = _listenerSnapshot([_remoteListener(3000)]);
      final session = _ConcurrentAutomaticForwardTestSession(
        connectionId: 7,
        hostId: 42,
        client: client,
        config: const SshConnectionConfig(
          hostname: 'dev.example.com',
          port: 22,
          username: 'tester',
        ),
        snapshot: snapshot,
      );
      addTearDown(() async {
        if (!session.firstStartGate.isCompleted) {
          session.firstStartGate.complete();
        }
        await session.configureAutomaticPortForwarding(enabled: false);
        if (!stdout.isClosed) {
          await stdout.close();
        }
        if (!done.isCompleted) {
          done.complete();
        }
      });

      final configured = session.configureAutomaticPortForwarding(
        enabled: true,
        proxyHost: 'dev-box.localhost',
      );
      await untilCalled(() => client.execute(any(), pty: any(named: 'pty')));
      stdout.add(
        Uint8List.fromList(
          utf8.encode(
            '$_automaticPortWatcherSnapshotBeginMarker\n'
            'LISTEN 127.0.0.1:3000\n'
            '$_automaticPortWatcherSnapshotEndMarker\n',
          ),
        ),
      );
      await _waitUntil(() => session.startCount == 1);

      await stdout.close();
      done.complete();
      await _waitUntil(() => session.discoveryCount > 0);
      await pumpEventQueue();

      expect(session.startCount, 1);
      session.firstStartGate.complete();
      await configured;
      await pumpEventQueue();
      expect(session.startCount, 1);
      expect(session.automaticForwardedRemotePorts, {3000});
    });

    test('reclassifies listeners after mux process roots arrive', () async {
      final client = MockSshClient();
      final watchers = [MockSessionWithChannel(), MockSessionWithChannel()];
      final stdoutControllers = [
        StreamController<Uint8List>(),
        StreamController<Uint8List>(),
      ];
      final doneCompleters = [Completer<void>(), Completer<void>()];
      var watcherIndex = 0;
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async {
            final index = watcherIndex++;
            return watchers[index];
          });
      for (var index = 0; index < watchers.length; index++) {
        when(() => watchers[index].stdout)
            .thenAnswer((_) => stdoutControllers[index].stream);
        when(() => watchers[index].stderr)
            .thenAnswer((_) => const Stream.empty());
        when(() => watchers[index].done)
            .thenAnswer((_) => doneCompleters[index].future);
        when(watchers[index].close).thenAnswer((_) {});
      }
      final session = _testSession(
        client,
        connectionId: 7,
        hostname: 'dev.example.com',
      );
      addTearDown(() async {
        for (final completer in doneCompleters) {
          if (!completer.isCompleted) {
            completer.complete();
          }
        }
        await session.configureAutomaticPortForwarding(enabled: false);
        for (final controller in stdoutControllers) {
          if (!controller.isClosed) {
            await controller.close();
          }
        }
      });

      final configured = session.configureAutomaticPortForwarding(
        enabled: true,
        proxyHost: 'dev-box.localhost',
      );
      await _waitUntil(() => watcherIndex == 1);
      stdoutControllers[0].add(
        Uint8List.fromList(
          utf8.encode(
            '$_automaticPortWatcherSnapshotBeginMarker\n'
            'LISTEN 0 4096 127.0.0.1:4898 0.0.0.0:* '
            'users:(("node",pid=42,fd=9))\n'
            '$_automaticPortWatcherSnapshotEndMarker\n',
          ),
        ),
      );
      await configured;
      await _waitUntil(() => session.activeTunnels.isNotEmpty);
      expect(session.activeTunnels.single.isShellRelated, isFalse);

      final rootsUpdated = session.updateAutomaticPortForwardProcessRoots({
        7300,
      });
      await pumpEventQueue();
      expect(
        watcherIndex,
        1,
        reason: 'a replacement must wait for the old SSH channel to close',
      );
      doneCompleters[0].complete();
      await _waitUntil(() => watcherIndex == 2);
      stdoutControllers[1].add(
        Uint8List.fromList(
          utf8.encode(
            '$_automaticPortWatcherSnapshotBeginMarker\n'
            '__monkeyssh_shell_descendant_pids__:42\n'
            'LISTEN 0 4096 127.0.0.1:4898 0.0.0.0:* '
            'users:(("node",pid=42,fd=9))\n'
            '$_automaticPortWatcherSnapshotEndMarker\n',
          ),
        ),
      );
      await rootsUpdated;
      await _waitUntil(() => session.activeTunnels.single.isShellRelated);

      expect(session.activeTunnels.single.remotePort, 4898);
      expect(session.activeTunnels.single.isShellRelated, isTrue);
    });

    group('process roots that change while a watcher opens', () {
      // One listener, started from pane 200. Like the real script, the fake
      // marks the descendants of the roots in the watcher's own command.
      late List<String> watcherRoots;
      late List<Completer<void>> openings;
      late int openChannels;
      late SshSession session;

      void connect({String remoteVersion = 'SSH-2.0-OpenSSH_9.6'}) {
        watcherRoots = [];
        openings = [];
        openChannels = 0;
        final client = MockSshClient();
        when(() => client.remoteVersion).thenReturn(remoteVersion);
        when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
          invocation,
        ) async {
          final roots =
              RegExp(r'''root_pids=['"]*([\d,]*)''')
                  .firstMatch(invocation.positionalArguments.first as String)
                  ?.group(1) ??
              '';
          watcherRoots.add(roots);
          expect(++openChannels, 1, reason: 'the old channel must close');
          final opening = Completer<void>();
          openings.add(opening);
          await opening.future;
          final watcher = MockSessionWithChannel();
          final done = Completer<void>();
          when(() => watcher.stdout).thenAnswer(
            (_) => Stream.multi(
              (stdout) => stdout.add(
                utf8.encode(
                  '$_automaticPortWatcherSnapshotBeginMarker\n'
                  '__monkeyssh_shell_descendant_pids__:'
                  '${roots.contains('200') ? 42 : ''}\n'
                  'LISTEN 0 4096 127.0.0.1:4898 0.0.0.0:* '
                  'users:(("node",pid=42,fd=9))\n'
                  '$_automaticPortWatcherSnapshotEndMarker\n',
                ),
              ),
            ),
          );
          when(() => watcher.stderr).thenAnswer((_) => const Stream.empty());
          when(() => watcher.done).thenAnswer((_) => done.future);
          when(watcher.close).thenAnswer((_) {
            openChannels--;
            done.complete();
          });
          return watcher;
        });
        session = _testSession(
          client,
          connectionId: 7,
          hostname: 'dev.example.com',
        );
        addTearDown(
          () => session.configureAutomaticPortForwarding(enabled: false),
        );
      }

      Future<void> finishOpening(int index) async {
        await _waitUntil(() => openings.length > index);
        openings[index].complete();
      }

      test('keep the forward of a pane that is back in time', () async {
        connect();
        await session.updateAutomaticPortForwardProcessRoots({100, 200});
        final configured = session.configureAutomaticPortForwarding(
          enabled: true,
          proxyHost: 'dev-box.localhost',
          includeHostLevelListeners: false,
        );
        await finishOpening(0);
        await configured;
        final localPort = session.activeTunnels.single.localPort;

        final updated = session.updateAutomaticPortForwardProcessRoots({100});
        await _waitUntil(() => openings.length == 2);
        await session.updateAutomaticPortForwardProcessRoots({100, 200});
        await finishOpening(1);
        await finishOpening(2);
        await updated;

        expect(watcherRoots, ['100,200', '100', '100,200']);
        expect(session.activeTunnels.single.isShellRelated, isTrue);
        expect(session.activeTunnels.single.localPort, localPort);
      });

      test('reach the first watcher', () async {
        connect();
        final configured = session.configureAutomaticPortForwarding(
          enabled: true,
          proxyHost: 'dev-box.localhost',
        );
        await _waitUntil(() => openings.length == 1);
        await session.updateAutomaticPortForwardProcessRoots({100, 200});
        await finishOpening(0);
        await finishOpening(1);
        await configured;

        expect(watcherRoots, ['', '100,200']);
        expect(session.activeTunnels.single.isShellRelated, isTrue);
      });

      test('never reopen a Windows watcher', () async {
        connect(remoteVersion: 'SSH-2.0-OpenSSH_for_Windows_9.5');
        final configured = session.configureAutomaticPortForwarding(
          enabled: true,
          proxyHost: 'dev-box.localhost',
        );
        await _waitUntil(() => openings.length == 1);
        await session.updateAutomaticPortForwardProcessRoots({100, 200});
        await finishOpening(0);
        await configured;

        expect(openings, hasLength(1));
        expect(session.automaticPortForwardWatcherActive, isTrue);
      });
    });

    test(
      'does not restart Windows port watcher when mux process roots change',
      () async {
        final client = MockSshClient();
        when(() => client.remoteVersion)
            .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
        final stdoutController = StreamController<Uint8List>();
        final doneCompleter = Completer<void>();
        var watcherCount = 0;

        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async {
              watcherCount += 1;
              final watcher = MockSessionWithChannel();
              when(() => watcher.stdout)
                  .thenAnswer((_) => stdoutController.stream);
              when(() => watcher.stderr)
                  .thenAnswer((_) => const Stream.empty());
              when(() => watcher.done).thenAnswer((_) => doneCompleter.future);
              when(watcher.close).thenReturn(null);
              return watcher;
            });

        final session = _testSession(
          client,
          connectionId: 7,
          hostname: 'dev.example.com',
        );
        addTearDown(() async {
          if (!doneCompleter.isCompleted) {
            doneCompleter.complete();
          }
          await session.configureAutomaticPortForwarding(enabled: false);
          if (!stdoutController.isClosed) {
            await stdoutController.close();
          }
        });

        final configured = session.configureAutomaticPortForwarding(
          enabled: true,
          proxyHost: 'dev-box.localhost',
        );
        await _waitUntil(() => watcherCount == 1);
        stdoutController.add(
          Uint8List.fromList(
            utf8.encode(
              '$_automaticPortWatcherSnapshotBeginMarker\n'
              'LISTEN 127.0.0.1:4898\n'
              '$_automaticPortWatcherSnapshotEndMarker\n',
            ),
          ),
        );
        await configured;
        await _waitUntil(() => session.activeTunnels.isNotEmpty);

        // Windows listener discovery is host-level and ignores pane PIDs, so
        // MonkeyMux window open/close updates must not tear down and restart
        // the watcher channel.
        await session.updateAutomaticPortForwardProcessRoots({7300});
        await session.updateAutomaticPortForwardProcessRoots({7300, 7400});
        await pumpEventQueue();

        expect(watcherCount, 1);
      },
    );

    test('does not poll after watcher reports discovery unsupported', () async {
      final client = MockSshClient();
      final watcher = MockSessionWithChannel();
      final stdout = StreamController<Uint8List>();
      final done = Completer<void>();
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async => watcher);
      when(() => watcher.stdout).thenAnswer((_) => stdout.stream);
      when(() => watcher.stderr).thenAnswer((_) => const Stream.empty());
      when(() => watcher.done).thenAnswer((_) => done.future);
      when(watcher.close).thenAnswer((_) {});
      final session = _testSession(
        client,
        connectionId: 7,
        hostname: 'dev.example.com',
      );
      addTearDown(() async {
        await session.configureAutomaticPortForwarding(enabled: false);
        if (!stdout.isClosed) {
          await stdout.close();
        }
        if (!done.isCompleted) {
          done.complete();
        }
      });

      final configured = session.configureAutomaticPortForwarding(
        enabled: true,
        proxyHost: 'dev-box.localhost',
      );
      await untilCalled(() => client.execute(any(), pty: any(named: 'pty')));
      stdout.add(
        Uint8List.fromList(
          utf8.encode(
            '$_automaticPortWatcherSnapshotBeginMarker\n'
            'LISTEN 127.0.0.1:3000\n'
            '$_automaticPortWatcherSnapshotEndMarker\n',
          ),
        ),
      );
      await configured;
      await _waitUntil(
        () => session.automaticForwardedRemotePorts.contains(3000),
      );

      stdout.add(
        Uint8List.fromList(
          utf8.encode(
            '$_automaticPortWatcherSnapshotBeginMarker\n'
            '$_automaticPortDiscoveryUnavailableMarker\n'
            '$_automaticPortWatcherSnapshotEndMarker\n',
          ),
        ),
      );
      await _waitUntil(() => session.automaticForwardedRemotePorts.isEmpty);
      await stdout.close();
      done.complete();
      await pumpEventQueue();

      expect(session.automaticPortForwardWatcherActive, isFalse);
      expect(session.automaticPortForwardDiscoveryActive, isFalse);
      expect(session.automaticForwardedRemotePorts, isEmpty);
      verify(() => client.execute(any(), pty: any(named: 'pty'))).called(1);
    });

    test(
      'falls back to periodic scans if the watcher channel closes',
      () async {
        final client = MockSshClient();
        final watcher = MockSessionWithChannel();
        final watcherStdout = StreamController<Uint8List>();
        final watcherDone = Completer<void>();
        final scan = MockSessionWithChannel();
        _stubSessionStreams(
          scan,
          stdout:
              'LISTEN 127.0.0.1:3000\n'
              '__monkeyssh_port_discovery_done__\n',
        );
        var executeCount = 0;
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async {
              executeCount++;
              return executeCount == 1 ? watcher : scan;
            });
        when(() => watcher.stdout).thenAnswer((_) => watcherStdout.stream);
        when(() => watcher.stderr).thenAnswer((_) => const Stream.empty());
        when(() => watcher.done).thenAnswer((_) => watcherDone.future);
        when(watcher.close).thenAnswer((_) {});
        final session = _testSession(
          client,
          connectionId: 7,
          hostname: 'dev.example.com',
        );
        addTearDown(() async {
          await session.configureAutomaticPortForwarding(enabled: false);
          if (!watcherStdout.isClosed) {
            await watcherStdout.close();
          }
          if (!watcherDone.isCompleted) {
            watcherDone.complete();
          }
        });

        final configured = session.configureAutomaticPortForwarding(
          enabled: true,
          proxyHost: 'dev-box.localhost',
        );
        await untilCalled(() => client.execute(any(), pty: any(named: 'pty')));
        watcherStdout.add(
          Uint8List.fromList(
            utf8.encode(
              '$_automaticPortWatcherSnapshotBeginMarker\n'
              'LISTEN 127.0.0.1:3000\n'
              '$_automaticPortWatcherSnapshotEndMarker\n',
            ),
          ),
        );
        await configured;
        await _waitUntil(
          () => session.automaticForwardedRemotePorts.contains(3000),
        );

        await watcherStdout.close();
        watcherDone.complete();
        await _waitUntil(
          () =>
              session.automaticPortForwardDiscoveryActive && executeCount >= 2,
        );

        expect(session.automaticPortForwardWatcherActive, isFalse);
        expect(session.automaticPortForwardDiscoveryActive, isTrue);
        expect(executeCount, 2);
      },
    );
  });

  test('session keeps MonkeyMux host resize gating for terminal lifetime', () {
    final session = _testSession(
      MockSshClient(),
      hostId: 1,
      hostname: 'example.com',
    );
    final terminal = session.getOrCreateTerminal()
      ..resize(80, 24)
      ..write('\x1b[?8;30;100t');
    expect(terminal.viewWidth, 80);
    expect(terminal.hostResizeGeneration, 0);

    session.remoteMuxBackend = RemoteMuxBackend.monkeyMux;
    terminal.write('\x1b[?8;30;100t');
    expect(terminal.viewWidth, 100);
    expect(terminal.viewHeight, 30);
    expect(terminal.hostResizeGeneration, 1);

    session.remoteMuxBackend = RemoteMuxBackend.tmux;
    terminal.write('\x1b[?8;40;120t');
    expect(terminal.viewWidth, 100);
    expect(terminal.viewHeight, 30);
    expect(terminal.hostResizeGeneration, 1);
  });

  group('remoteVersionIndicatesWindows', () {
    test('detects Windows OpenSSH identification strings', () {
      expect(
        remoteVersionIndicatesWindows('SSH-2.0-OpenSSH_for_Windows_9.5'),
        isTrue,
      );
      expect(
        remoteVersionIndicatesWindows('SSH-2.0-OpenSSH_for_Windows_8.1'),
        isTrue,
      );
    });

    test('is case-insensitive', () {
      expect(
        remoteVersionIndicatesWindows('SSH-2.0-someserver_WINDOWS_1.0'),
        isTrue,
      );
    });

    test('returns false for POSIX servers', () {
      expect(remoteVersionIndicatesWindows('SSH-2.0-OpenSSH_9.6'), isFalse);
      expect(
        remoteVersionIndicatesWindows('SSH-2.0-OpenSSH_8.9p1 Ubuntu-3'),
        isFalse,
      );
      expect(
        remoteVersionIndicatesWindows('SSH-2.0-dropbear_2022.83'),
        isFalse,
      );
    });

    test('returns false for unknown or empty identification strings', () {
      expect(remoteVersionIndicatesWindows(null), isFalse);
      expect(remoteVersionIndicatesWindows(''), isFalse);
    });
  });

  group('terminal metadata helpers', () {
    test('parses and formats working directory metadata', () {
      final uri = parseTerminalWorkingDirectoryUri([
        'file://remote.example.com/Users/tester/project%20name',
      ]);

      expect(uri, isNotNull);
      expect(
        resolveTerminalWorkingDirectoryPath(uri),
        '/Users/tester/project name',
      );
      expect(
        formatTerminalWorkingDirectoryLabel(uri),
        'remote.example.com:/Users/tester/project name',
      );
    });

    test('parses OSC 633, OSC 9;9, and iTerm2 working directories', () {
      final vscode = parseTerminalShellWorkingDirectoryOsc('633', const [
        'P',
        'Cwd=/home/demo/project',
      ]);
      final conEmu = parseTerminalShellWorkingDirectoryOsc('9', const [
        '9',
        r'C:\Users\demo\project',
      ]);
      final remoteHost = parseTerminalReportedRemoteHost(const [
        'RemoteHost=demo@build.example.com',
      ]);
      final iterm = parseTerminalShellWorkingDirectoryOsc('1337', const [
        'CurrentDir=/srv/project',
      ], remoteHost: remoteHost);

      expect(resolveTerminalWorkingDirectoryPath(vscode), '/home/demo/project');
      expect(
        resolveTerminalWorkingDirectoryPath(
          parseTerminalShellWorkingDirectoryOsc('633', const [
            'P',
            'Cwd=/home/demo/project',
            '',
          ]),
        ),
        '/home/demo/project',
      );
      expect(
        resolveTerminalWorkingDirectoryPath(conEmu),
        '/C:/Users/demo/project',
      );
      expect(iterm?.host, 'build.example.com');
      expect(resolveTerminalWorkingDirectoryPath(iterm), '/srv/project');
      expect(parseTerminalWorkingDirectoryValue('relative/path'), isNull);
    });

    test('falls back to the raw working-directory path on bad encoding', () {
      final uri = Uri.parse('file://remote.example.com/Users/tester/100%');

      expect(resolveTerminalWorkingDirectoryPath(uri), '/Users/tester/100%');
      expect(
        formatTerminalWorkingDirectoryLabel(uri),
        'remote.example.com:/Users/tester/100%',
      );
    });

    test('preserves shell state transitions and exit codes', () {
      final promptState = applyTerminalShellIntegrationOsc(
        const ['A'],
        previousStatus: null,
        previousExitCode: null,
      );
      expect(promptState.status, TerminalShellStatus.prompt);
      expect(promptState.lastExitCode, isNull);

      for (final mark in ['B', 'I']) {
        expect(
          applyTerminalShellIntegrationOsc(
            [mark],
            previousStatus: TerminalShellStatus.prompt,
            previousExitCode: 3,
          ),
          (status: TerminalShellStatus.editingCommand, lastExitCode: null),
          reason: mark,
        );
      }

      final runningState = applyTerminalShellIntegrationOsc(
        const ['C'],
        previousStatus: promptState.status,
        previousExitCode: promptState.lastExitCode,
      );
      expect(runningState.status, TerminalShellStatus.runningCommand);
      expect(runningState.lastExitCode, isNull);

      final exitState = applyTerminalShellIntegrationOsc(
        const ['D', '17'],
        previousStatus: runningState.status,
        previousExitCode: runningState.lastExitCode,
      );
      expect(exitState.status, TerminalShellStatus.prompt);
      expect(exitState.lastExitCode, 17);
      expect(
        describeTerminalShellStatus(
          exitState.status,
          lastExitCode: exitState.lastExitCode,
        ),
        'Exit 17',
      );
    });

    test(
      'preserves the previous exit code when OSC 133 exit code is invalid',
      () {
        final exitState = applyTerminalShellIntegrationOsc(
          const ['D', 'bad'],
          previousStatus: TerminalShellStatus.runningCommand,
          previousExitCode: 17,
        );

        expect(exitState.status, TerminalShellStatus.prompt);
        expect(exitState.lastExitCode, 17);
      },
    );

    test('reads the shell status a MonkeyMux replay ends with', () {
      // The screen model's frames (remote/monkeymux/vtscreen_prompt.go)
      // re-emit the marks of every prompt they paint, and end with the status
      // and exit code the model has. A running command's C is emitted where
      // its output begins, so the command mark lands on that row.
      final fixture = File(
        'remote/monkeymux/testdata/semantic_prompt_parity.json',
      );
      if (!fixture.existsSync()) {
        markTestSkipped('fixture unavailable');
        return;
      }
      final cases = jsonDecode(fixture.readAsStringSync()) as List<dynamic>;
      const expected = <String, ({TerminalShellStatus status, int? exit, List<int> marks})>{
        'a replayed screen keeps every earlier prompt': (
          status: TerminalShellStatus.editingCommand,
          exit: null,
          marks: [1],
        ),
        // A command without output started on the row its prompt's successor
        // took, which the frame paints as a prompt: no mark comes back.
        'a replayed prompt keeps the exit status of the last command': (
          status: TerminalShellStatus.prompt,
          exit: 1,
          marks: [],
        ),
        'a replayed running command keeps the prompt above it': (
          status: TerminalShellStatus.runningCommand,
          exit: null,
          marks: [1],
        ),
        'a replayed alternate screen keeps the marks of both screens': (
          status: TerminalShellStatus.editingCommand,
          exit: null,
          marks: [],
        ),
        // C arrived on the input row: the command starts there.
        'a replayed program started on its input row keeps the prompt behind it':
            (
              status: TerminalShellStatus.runningCommand,
              exit: null,
              marks: [0],
            ),
        // The prompt is above the model's scrollback: the command starts
        // on the first replayed line.
        'a replayed running command whose prompt scrolled out keeps its mark': (
          status: TerminalShellStatus.runningCommand,
          exit: null,
          marks: [0],
        ),
        'a replayed running command that wrote over its prompt row keeps running':
            (
              status: TerminalShellStatus.runningCommand,
              exit: null,
              marks: [0],
            ),
        // The C comes again where it was after the saved cursor's glyph
        // is printed again as input: no mark on the cursor's row.
        'a replayed running command keeps the saved cursor waiting to wrap on its input':
            (
              status: TerminalShellStatus.runningCommand,
              exit: null,
              marks: [1],
            ),
      };
      final seen = <String>{};
      for (final raw in cases) {
        final testCase = raw as Map<String, dynamic>;
        final frame = testCase['frame'] as String?;
        if (frame == null) continue;
        final name = testCase['name'] as String;
        final size = (testCase['size'] as List).cast<int>();
        // As many lines as the app keeps: more than the model's scrollback.
        final terminal = Terminal(maxLines: 10000)..resize(size[0], size[1]);
        final tracker = TerminalCommandMarkTracker()..attach(terminal);
        // The status another window left behind.
        ({TerminalShellStatus? status, int? lastExitCode}) state = (
          status: TerminalShellStatus.runningCommand,
          lastExitCode: 7,
        );
        terminal
          ..onPrivateOSC = (code, args) {
            tracker.handlePrivateOsc(code, args);
            if (code != '133' && code != '633') return;
            state = applyTerminalShellIntegrationOsc(
              args,
              previousStatus: state.status,
              previousExitCode: state.lastExitCode,
            );
          }
          ..write(frame);
        final want = expected[name];
        if (want == null) continue;
        seen.add(name);
        expect(state.status, want.status, reason: name);
        expect(state.lastExitCode, want.exit, reason: name);
        // On the main screen: the alternate screen a program shows has none.
        if (terminal.isUsingAltBuffer) terminal.write('\x1b[?1049l');
        expect(tracker.debugMarkRows, want.marks, reason: name);
      }
      expect(seen, expected.keys.toSet());
    });

    test('passes insert mode through for the terminal to shift cells', () {
      final terminal = Terminal(maxLines: 100);
      final decoder = TerminalXtermOutputDecoder();
      const input = 'abcdef\r\x1b[3C\x1b[4hXY';
      final output = decoder.add(input: input);

      terminal.write(output);

      expect(decoder.pendingCodeUnits, 0);
      expect(output, input);
      expect(terminal.lines[0].getText(0, 8), 'abcXYdef');
    });

    test('keeps the last cell of a full row in insert mode', () {
      final terminal = Terminal(maxLines: 100)..resize(5, 2);
      final decoder = TerminalXtermOutputDecoder();

      terminal.write(decoder.add(input: '\x1b[4habcdef'));

      expect(terminal.lines[0].getText(), 'abcde');
      expect(terminal.lines[1].getText().trimRight(), 'f');
    });

    test('releases a sequence CAN or SUB cancels', () {
      for (final cancel in ['\x18', '\x1a']) {
        for (final start in [
          '\x1b]0;tit',
          '\x1b_Ga=q',
          '\x1bP1\$r',
          '\x1b[3',
        ]) {
          final terminal = Terminal(maxLines: 100);
          final decoder = TerminalXtermOutputDecoder();

          terminal.write(decoder.add(input: '$start${cancel}VISIBLE'));

          expect(decoder.pendingCodeUnits, 0, reason: start);
          expect(terminal.lines[0].getText().trimRight(), 'VISIBLE');
        }
      }
    });

    test('releases a string an escape sequence ends unfinished', () {
      for (final start in ['\x1b]0;tit', '\x1b_Ga=q', '\x1bP1\$r']) {
        final terminal = Terminal(maxLines: 100);
        final decoder = TerminalXtermOutputDecoder();

        terminal
          ..write(decoder.add(input: '$start\x1b[31mVIS'))
          ..write(decoder.add(input: '\x1b'))
          ..write(decoder.add(input: '[0mIBLE'));

        expect(decoder.pendingCodeUnits, 0, reason: start);
        expect(terminal.lines[0].getText().trimRight(), 'VISIBLE');
        expect(terminal.lines[0].getForeground(0), isNot(0), reason: start);
      }
    });

    test('adapts split insert mode sequences across chunks', () {
      final terminal = Terminal(maxLines: 100);
      final decoder = TerminalXtermOutputDecoder();
      final first = decoder.add(input: 'abcdef\r\x1b[3C\x1b[');
      terminal.write(first);

      expect(decoder.pendingCodeUnits, '\x1b['.length);
      final second = decoder.add(input: '4hZ\x1b[4lQ');
      terminal.write(second);

      expect(decoder.pendingCodeUnits, 0);
      expect(second, '\x1b[4hZ\x1b[4lQ');
      expect(terminal.lines[0].getText(0, 7), 'abcZQef');
    });

    test('accumulates fragmented multi-megabyte APC only once', () {
      final body = 'QUJDREVGR0g=' * 350000;
      final apc = '\x1b_Gf=100,a=T;$body\x1b\\';
      for (final sliceSize in [1023, 65536]) {
        final decoder = TerminalXtermOutputDecoder();
        // Leave the final backslash for a separate call to split ST.
        for (var offset = 0; offset < apc.length - 1; offset += sliceSize) {
          final end = (offset + sliceSize).clamp(0, apc.length - 1);
          expect(decoder.add(input: apc.substring(offset, end)), isEmpty);
          expect(decoder.pendingCodeUnits, end);
          expect(decoder.materializedSequenceCodeUnits, 0);
        }
        expect(decoder.add(input: r'\'), apc);
        expect(decoder.pendingCodeUnits, 0);
        expect(decoder.materializedSequenceCodeUnits, apc.length);
      }
    });

    test('retains a surrogate split across input chunks', () {
      final decoder = TerminalXtermOutputDecoder();
      expect(decoder.add(input: '\x1b[4h\uD83D'), '\x1b[4h');
      expect(decoder.pendingCodeUnits, 1);
      expect(decoder.add(input: '\uDC4DZ'), '👍Z');
      expect(decoder.pendingCodeUnits, 0);
    });

    test(
      'a multi-chunk image survives the adapt+xterm pipeline without leaking '
      'base64 as text',
      () {
        // Split both Kitty continuation APC payloads and their terminators.
        final rgba = base64.encode(
          Uint8List.fromList(
            List<int>.generate(40 * 40 * 4, (i) => (i * 37 + 11) & 0xFF),
          ),
        );
        final chunks = <String>[];
        for (var offset = 0; offset < rgba.length; offset += 4096) {
          final end = offset + 4096 > rgba.length ? rgba.length : offset + 4096;
          final isLast = end >= rgba.length;
          final more = isLast ? '0' : '1';
          if (offset == 0) {
            chunks.add(
              '\x1b_Ga=t,i=93,f=32,s=40,v=40,m=$more;'
              '${rgba.substring(offset, end)}\x1b\\',
            );
          } else {
            chunks.add('\x1b_Gm=$more;${rgba.substring(offset, end)}\x1b\\');
          }
        }
        final stream = 'BEGIN${chunks.join()}END';
        expect(chunks.length, greaterThan(1), reason: 'must be multi-chunk');

        for (final sliceSize in <int>[1, 13, 200, 4096]) {
          final terminal = Terminal(maxLines: 100);
          final decoder = TerminalXtermOutputDecoder();
          for (var offset = 0; offset < stream.length; offset += sliceSize) {
            final end = offset + sliceSize > stream.length
                ? stream.length
                : offset + sliceSize;
            terminal.write(decoder.add(input: stream.substring(offset, end)));
          }

          expect(
            decoder.pendingCodeUnits,
            0,
            reason: 'slice $sliceSize left a partial',
          );
          expect(
            terminal.buffer.getText().replaceAll('\n', ''),
            'BEGINEND',
            reason: 'slice $sliceSize leaked image payload into the buffer',
          );
          expect(terminal.heldImageSignatures().keys, <int>[
            93,
          ], reason: 'slice $sliceSize must reassemble exactly one image');
        }
      },
    );

    test('strips private CSI modifier controls that xterm treats as SGR', () {
      final decoder = TerminalXtermOutputDecoder();
      final first = decoder.add(input: 'before\x1b[>4;');
      expect(decoder.pendingCodeUnits, '\x1b[>4;'.length);
      final second = decoder.add(input: '1mafter');

      expect(first, 'before');
      expect(second, 'after');
      expect(decoder.pendingCodeUnits, 0);
    });

    test('insert mode shifts by the cell width the buffer uses', () {
      // U+231A is wide and U+0301 takes no cell in the buffer's width table.
      final terminal = Terminal(maxLines: 100)..resize(20, 2);
      final decoder = TerminalXtermOutputDecoder();
      terminal.write(
        decoder.add(input: 'abcdef\r\x1b[4h\u231Ae\u0301\u{1F44D}'),
      );

      expect(terminal.buffer.cursorX, 5);
      expect(terminal.lines[0].getText(5, 11), 'abcdef');
    });

    test('unwraps complete tmux passthrough sequences', () {
      final decoder = TerminalTmuxPassthroughDecoder();
      final result = decoder.add(
        'before\x1bPtmux;\x1b\x1b]11;?\x07\x1b\\after',
      );

      expect(result, 'before\x1b]11;?\x07after');
      expect(decoder.add(''), isEmpty);
    });

    test('preserves split tmux passthrough sequences across chunks', () {
      final decoder = TerminalTmuxPassthroughDecoder();
      final first = decoder.add('before\x1bPtmux;\x1b');

      expect(first, 'before');
      expect(decoder.add(''), isEmpty);

      final second = decoder.add('\x1b[?1004\$p\x1b\\after');

      expect(second, '\x1b[?1004\$pafter');
      expect(decoder.add(''), isEmpty);
    });

    test('preserves split tmux passthrough sequence starts', () {
      final decoder = TerminalTmuxPassthroughDecoder();
      final first = decoder.add('before\x1bPtm');

      expect(first, 'before');
      expect(decoder.add(''), isEmpty);

      final second = decoder.add('ux;\x1b\x1b[14t\x1b\\after');

      expect(second, '\x1b[14tafter');
      expect(decoder.add(''), isEmpty);
    });

    test('decodes a long fragmented passthrough without emitting a partial payload', () {
      final decoder = TerminalTmuxPassthroughDecoder();
      final chunk = 'x' * 4096;
      expect(decoder.add('before\x1bPtmux;'), 'before');
      for (var index = 0; index < 256; index++) {
        expect(decoder.add(chunk), isEmpty);
      }
      expect(decoder.add('\x1b'), isEmpty);
      expect(decoder.add(r'\after'), '${chunk * 256}after');
    });

    test('preserves every split boundary and ordinary escape sequence', () {
      const input = 'plain\x1b[31m\x1bPtm\x1bPtmux;A\x1b\x1b\\B\x1bX\x1b\\tail';
      const expected = 'plain\x1b[31m\x1bPtmA\x1b\\B\x1bXtail';
      for (var split = 0; split <= input.length; split++) {
        final decoder = TerminalTmuxPassthroughDecoder();
        expect(
          decoder.add(input.substring(0, split)) +
              decoder.add(input.substring(split)),
          expected,
        );
      }
      final decoder = TerminalTmuxPassthroughDecoder();
      expect(input.split('').map(decoder.add).join(), expected);
    });

    test('reset discards partial prefixes, payloads and escape bytes', () {
      final decoder = TerminalTmuxPassthroughDecoder();
      for (final partial in [
        '\x1bPtm',
        '\x1bPtmux;discard',
        '\x1bPtmux;discard\x1b',
      ]) {
        expect(decoder.add(partial), isEmpty);
        decoder.reset();
        expect(decoder.add('fresh\x1bPtmux;ok\x1b\\'), 'freshok');
      }
    });

    test(
      'unwraps tmux-passthrough Kitty graphics query and virtual placement',
      () {
        final decoder = TerminalTmuxPassthroughDecoder();
        final responses = <String>[];
        final terminal = Terminal()
          ..kittyGraphicsTransmissionReplies = false
          ..onOutput = responses.add;

        final unwrapped = decoder.add(
          '\x1bPtmux;\x1b\x1b_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\x1b\x1b\\\x1b\\'
          '\x1bPtmux;\x1b\x1b_Ga=t,U=1,f=32,s=1,v=1,i=42,c=2,r=2,q=2;/wAA/w==\x1b\x1b\\\x1b\\',
        );
        terminal.write(unwrapped);

        expect(responses, ['\x1b_Gi=31;OK\x1b\\']);
        expect(terminal.graphics.hasPendingImage(42), isTrue);
        final placement = terminal.graphics.virtualPlacementById(42);
        expect(placement, isNotNull);
        expect((placement!.cols, placement.rows), (2, 2));
      },
    );

    test('answers terminal window and cell size reports', () {
      final result = buildTerminalWindowControlQueryResponses(
        input: 'before\x1b[14tmiddle\x1b[16tafter',
        pendingInput: '',
        metrics: const (
          columns: 80,
          rows: 24,
          pixelWidth: 960,
          pixelHeight: 480,
        ),
      );

      expect(result.response, '\x1b[4;480;960t\x1b[6;20;12t');
      expect(result.pendingInput, isEmpty);
    });

    test('preserves split terminal size report queries across chunks', () {
      final first = buildTerminalWindowControlQueryResponses(
        input: 'before\x1b[1',
        pendingInput: '',
        metrics: const (
          columns: 80,
          rows: 24,
          pixelWidth: 960,
          pixelHeight: 480,
        ),
      );

      expect(first.response, isNull);
      expect(first.pendingInput, '\x1b[1');

      final second = buildTerminalWindowControlQueryResponses(
        input: '6tafter',
        pendingInput: first.pendingInput,
        metrics: const (
          columns: 80,
          rows: 24,
          pixelWidth: 960,
          pixelHeight: 480,
        ),
      );

      expect(second.response, '\x1b[6;20;12t');
      expect(second.pendingInput, isEmpty);
    });

    test('answers terminal theme mode report queries', () {
      final dark = buildTerminalWindowControlQueryResponses(
        input: 'before\x1b[?996nafter',
        pendingInput: '',
        metrics: null,
        theme: monkey_themes.TerminalThemes.defaultDarkTheme,
      );

      expect(dark.response, '\x1b[?997;1n');
      expect(dark.pendingInput, isEmpty);

      final light = buildTerminalWindowControlQueryResponses(
        input: 'before\x1b[?996nafter',
        pendingInput: '',
        metrics: null,
        theme: monkey_themes.TerminalThemes.defaultLightTheme,
      );

      expect(light.response, '\x1b[?997;2n');
      expect(light.pendingInput, isEmpty);
    });

    test('extracts color scheme update mode changes', () {
      final enabled = extractTerminalControlModeUpdates(
        input: 'before\x1b[?2031hafter',
        pendingInput: '',
      );

      expect(enabled.colorSchemeUpdatesMode, isTrue);
      expect(enabled.pendingInput, isEmpty);

      final first = extractTerminalControlModeUpdates(
        input: 'before\x1b[?203',
        pendingInput: '',
      );

      expect(first.colorSchemeUpdatesMode, isNull);
      expect(first.pendingInput, '\x1b[?203');

      final disabled = extractTerminalControlModeUpdates(
        input: '1lafter',
        pendingInput: first.pendingInput,
      );

      expect(disabled.colorSchemeUpdatesMode, isFalse);
      expect(disabled.pendingInput, isEmpty);
    });

    test('extracts win32-input-mode changes', () {
      final enabled = extractTerminalControlModeUpdates(
        input: 'before\x1b[?9001hafter',
        pendingInput: '',
      );

      expect(enabled.win32InputMode, isTrue);
      expect(enabled.colorSchemeUpdatesMode, isNull);
      expect(enabled.pendingInput, isEmpty);

      final first = extractTerminalControlModeUpdates(
        input: 'before\x1b[?900',
        pendingInput: '',
      );

      expect(first.win32InputMode, isNull);
      expect(first.pendingInput, '\x1b[?900');

      final disabled = extractTerminalControlModeUpdates(
        input: '1lafter',
        pendingInput: first.pendingInput,
      );

      expect(disabled.win32InputMode, isFalse);
      expect(disabled.pendingInput, isEmpty);
    });

    test('encodes BEL-terminated OSC and DCS responses', () {
      const osc = '\x1b]11;rgb:0000/0000/0000\x07';
      const dcs = '\x1bP>|MonkeySSH\x1b\\';

      expect(
        encodeTerminalResponsesForWin32InputMode(osc),
        osc.codeUnits.map((unit) => '\x1b[0;0;$unit;1;0;1_').join(),
      );
      expect(
        encodeTerminalResponsesForWin32InputMode(dcs),
        dcs.codeUnits.map((unit) => '\x1b[0;0;$unit;1;0;1_').join(),
      );
    });

    test('encodes only embedded OSC sequences within mixed output', () {
      const osc = '\x1b]10;rgb:1111/2222/3333\x1b\\';
      const data = 'a\x1b[1m$osc\x1b[?1004h';

      expect(
        encodeTerminalResponsesForWin32InputMode(data),
        'a\x1b[1m'
        '${osc.codeUnits.map((unit) => '\x1b[0;0;$unit;1;0;1_').join()}'
        '\x1b[?1004h',
      );
    });

    test('encodes a standalone Escape keystroke as win32 key events', () {
      expect(
        encodeTerminalInputForWin32InputMode('\x1b'),
        '\x1b[27;1;27;1;0;1_\x1b[27;1;27;0;0;1_',
      );
    });

    test('leaves unambiguous escape sequences and text unchanged', () {
      // Arrow keys, Alt+key, query replies and typed text already survive
      // ConPTY's input parser; only a bare ESC is ambiguous.
      for (final data in const [
        '',
        '\x1b[A',
        '\x1b[1;5C',
        '\x1bb',
        '\x1b\x1b',
        '\x1b[5;7R',
        '\x03',
        'esc',
      ]) {
        expect(encodeTerminalInputForWin32InputMode(data), data);
      }
    });

    test(
      'preserves split terminal theme mode report queries across chunks',
      () {
        final first = buildTerminalWindowControlQueryResponses(
          input: 'before\x1b[?99',
          pendingInput: '',
          metrics: null,
          theme: monkey_themes.TerminalThemes.defaultLightTheme,
        );

        expect(first.response, isNull);
        expect(first.pendingInput, '\x1b[?99');

        final second = buildTerminalWindowControlQueryResponses(
          input: '6nafter',
          pendingInput: first.pendingInput,
          metrics: null,
          theme: monkey_themes.TerminalThemes.defaultLightTheme,
        );

        expect(second.response, '\x1b[?997;2n');
        expect(second.pendingInput, isEmpty);
      },
    );
  });

  group('host key capture', () {
    test('captures host key bytes from fragmented SSH identification and kex packets', () async {
      final expectedHostKey = _ed25519HostKeyBlob([1, 2, 3, 4]);
      final kexReplyPacket = _sshBinaryPacket(
        _sshMessageWithHostKey(31, expectedHostKey),
      );

      await expectLater(
        _captureHostKeyFromHandshakeChunks(<Uint8List>[
          Uint8List.fromList(utf8.encode('SSH-2.0-test-server\r')),
          Uint8List.fromList(utf8.encode('\n')),
          Uint8List.sublistView(kexReplyPacket, 0, 3),
          Uint8List.sublistView(kexReplyPacket, 3, 9),
          Uint8List.sublistView(kexReplyPacket, 9),
        ]),
        completion(expectedHostKey),
      );
    });

    test(
      'fails host key capture when the handshake packet is too large',
      () async {
        await expectLater(
          _captureHostKeyFromHandshakeChunks(<Uint8List>[
            Uint8List.fromList(utf8.encode('SSH-2.0-test-server\r\n')),
            _oversizedPacketHeader(),
          ]),
          throwsA(
            isA<HostKeyVerificationException>().having(
              (error) => error.message,
              'message',
              contains('host-key capture limit'),
            ),
          ),
        );
      },
    );
  });

  group('SshConnectionConfig', () {
    group('fromHost', () {
      late AppDatabase db;

      setUp(() {
        db = AppDatabase.forTesting(NativeDatabase.memory());
      });

      tearDown(() async {
        await db.close();
      });

      test('creates config from host without key', () async {
        final hostId = await db
            .into(db.hosts)
            .insert(
              HostsCompanion.insert(
                label: 'Test Host',
                hostname: '10.0.0.1',
                username: 'root',
                port: const Value(2222),
                password: const Value('pass'),
              ),
            );
        final host = await (db.select(
          db.hosts,
        )..where((t) => t.id.equals(hostId))).getSingle();

        final config = SshConnectionConfig.fromHost(host);

        expect(config.hostname, '10.0.0.1');
        expect(config.port, 2222);
        expect(config.username, 'root');
        expect(config.password, 'pass');
        expect(config.privateKey, isNull);
        expect(config.identityKeys, isNull);
        expect(config.jumpHost, isNull);
      });

      test('creates config from host with key', () async {
        final keyId = await db
            .into(db.sshKeys)
            .insert(
              SshKeysCompanion.insert(
                name: 'Test Key',
                keyType: 'ed25519',
                publicKey: 'ssh-ed25519 AAAA...',
                privateKey: 'test-open-ssh-key-material\ntest\ntest-open-ssh-key-material-end',
                passphrase: const Value('keypass'),
              ),
            );
        final key = await (db.select(
          db.sshKeys,
        )..where((t) => t.id.equals(keyId))).getSingle();
        final hostId = await db
            .into(db.hosts)
            .insert(
              HostsCompanion.insert(
                label: 'Key Host',
                hostname: '10.0.0.2',
                username: 'admin',
                keyId: Value(keyId),
              ),
            );
        final host = await (db.select(
          db.hosts,
        )..where((t) => t.id.equals(hostId))).getSingle();

        final config = SshConnectionConfig.fromHost(host, key: key);

        expect(config.hostname, '10.0.0.2');
        expect(config.username, 'admin');
        expect(config.privateKey, contains('test-open-ssh-key-material'));
        expect(config.passphrase, 'keypass');
        expect(config.identityKeys, isNull);
      });

      test('creates config with jump host', () async {
        final hostId = await db
            .into(db.hosts)
            .insert(
              HostsCompanion.insert(
                label: 'Target Host',
                hostname: '10.0.0.3',
                username: 'deploy',
              ),
            );
        final host = await (db.select(
          db.hosts,
        )..where((t) => t.id.equals(hostId))).getSingle();

        const jumpConfig = SshConnectionConfig(
          hostname: 'bastion.example.com',
          port: 22,
          username: 'jumpuser',
        );

        final config = SshConnectionConfig.fromHost(
          host,
          jumpHostConfig: jumpConfig,
        );

        expect(config.hostname, '10.0.0.3');
        expect(config.identityKeys, isNull);
        expect(config.jumpHost, isNotNull);
        expect(config.jumpHost!.hostname, 'bastion.example.com');
      });
    });
  });

  group('SshSession terminal previews', () {
    tearDown(resetQueuedSshExecsForTesting);

    test('notifies preview listeners when the terminal theme changes', () {
      final session = _testSession(
        MockSshClient(),
        hostId: 2,
        hostname: 'example.com',
      );
      var notificationCount = 0;

      session
        ..addPreviewListener(() => notificationCount++)
        ..terminalTheme = monkey_themes.TerminalThemes.defaultDarkTheme
        ..terminalTheme = monkey_themes.TerminalThemes.defaultDarkTheme
        ..terminalTheme = monkey_themes.TerminalThemes.defaultLightTheme
        ..terminalTheme = null;

      expect(notificationCount, 3);
    });

    test('forwards execute requests with an optional PTY config', () async {
      final client = MockSshClient();
      final execSession = MockSessionWithChannel();
      final session = _testSession(client, hostId: 2, hostname: 'example.com');

      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async => execSession);

      final result = await session.execute(
        'tmux -CC attach-session -t test',
        pty: const SSHPtyConfig(width: 120, height: 30),
      );

      expect(result, same(execSession));
      verify(
        () => client.execute(
          'tmux -CC attach-session -t test',
          pty: const SSHPtyConfig(width: 120, height: 30),
        ),
      ).called(1);
    });

    test('opens interactive shells with a truecolor login bootstrap', () async {
      final client = MockSshClient();
      final shell = MockSessionWithChannel();
      final session = _testSession(client, hostId: 2, hostname: 'example.com');
      const pty = SSHPtyConfig(width: 120, height: 30);

      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async => shell);
      when(() => shell.stdout).thenAnswer((_) => const Stream.empty());
      when(() => shell.stderr).thenAnswer((_) => const Stream.empty());
      when(() => shell.done).thenAnswer((_) => Future<void>.value());

      final result = await session.getShell(pty: pty);

      expect(result, same(shell));
      verify(
        () => client.execute(_expectedLoginShellCommand(session), pty: pty),
      ).called(1);
      verifyNever(() => client.shell(pty: any(named: 'pty')));
      await session.closeShell(waitForStreams: false);
    });

    test('plain project login quotes the directory and rejects a fallback in home', () async {
      final client = MockSshClient();
      final session = SshSession(
        connectionId: 1,
        hostId: 1,
        client: client,
        config: const SshConnectionConfig(
          hostname: 'example.com',
          port: 22,
          username: 'demo',
        ),
        project: const HostProject(
          name: 'client',
          directory: r'~/web app/$(echo hi)',
        ),
      );
      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenThrow(SSHChannelRequestError('exec request rejected'));
      await expectLater(
        session.getShell(),
        throwsA(isA<SSHChannelRequestError>()),
      );
      final command =
          verify(() => client.execute(captureAny(), pty: any(named: 'pty')))
                  .captured
                  .single
              as String;
      const script =
          r'''unset CDPATH; cd "$HOME"'/web app/$(echo hi)' || exit 1; if [ -n "$SHELL" ]; then exec "$SHELL" -l; else exec /bin/sh; fi''';
      expect(command, endsWith(_quoteTestPosixShellArgument(script)));
      verifyNever(() => client.shell(pty: any(named: 'pty')));
    });

    test('opens commands without an outer PTY when requested', () async {
      final client = MockSshClient();
      final shell = MockSessionWithChannel();
      final session = _testSession(client, hostId: 2, hostname: 'example.com');
      const pty = SSHPtyConfig(width: 120, height: 30);

      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async => shell);
      when(() => shell.stdout).thenAnswer((_) => const Stream.empty());
      when(() => shell.stderr).thenAnswer((_) => const Stream.empty());
      when(() => shell.done).thenAnswer((_) => Completer<void>().future);

      final result = await session.getShell(
        pty: pty,
        requestPty: false,
        command: 'monkeymux attach test',
      );

      expect(result, same(shell));
      verify(
        () => client.execute(
          _expectedMarkedCommand(session, 'monkeymux attach test'),
        ),
      ).called(1);

      session.resizeShell(80, 24, 0, 0);
      verifyNever(() => shell.resizeTerminal(any(), any(), any(), any()));
      await session.closeShell(waitForStreams: false);
    });

    test('seeds terminalWindowMetrics from initial SSHPtyConfig pixel size for early CSI 14 t', () async {
      for (final requestPty in [true, false]) {
        final client = MockSshClient();
        final shell = MockSessionWithChannel();
        final stdoutController = StreamController<Uint8List>();
        final writes = <String>[];
        final session = _testSession(
          client,
          hostId: 2,
          hostname: 'example.com',
        );
        const pty = SSHPtyConfig(
          width: 48,
          height: 36,
          pixelWidth: 390,
          pixelHeight: 700,
        );

        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async => shell);
        when(() => shell.stdout).thenAnswer((_) => stdoutController.stream);
        when(() => shell.stderr).thenAnswer((_) => const Stream.empty());
        when(() => shell.done).thenAnswer((_) => Completer<void>().future);
        when(() => shell.resizeTerminal(any(), any(), any(), any()))
            .thenAnswer((_) {});
        when(() => shell.write(any())).thenAnswer((invocation) {
          final data = invocation.positionalArguments.single as Uint8List;
          writes.add(utf8.decode(data));
        });

        await session.getShell(
          pty: pty,
          requestPty: requestPty,
          command: requestPty ? null : 'monkeymux attach work',
        );
        expect(session.terminalWindowMetrics, (
          columns: 48,
          rows: 36,
          pixelWidth: 390,
          pixelHeight: 700,
        ));

        stdoutController.add(Uint8List.fromList(utf8.encode('\x1b[14t')));
        await Future<void>.delayed(const Duration(milliseconds: 50));

        expect(writes, contains('\x1b[4;700;390t'));
        if (!requestPty) {
          verifyNever(() => shell.resizeTerminal(any(), any(), any(), any()));
        }
        await stdoutController.close();
        await session.closeShell(waitForStreams: false);
      }
    });

    test(
      'emits shell done when a completed startup command has no login fallback',
      () async {
        final client = MockSshClient();
        final shell = MockSessionWithChannel();
        final shellDone = Completer<void>();
        final session = _testSession(
          client,
          hostId: 2,
          hostname: 'example.com',
        );

        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async => shell);
        when(() => shell.stdout).thenAnswer((_) => const Stream.empty());
        when(() => shell.stderr).thenAnswer((_) => const Stream.empty());
        when(() => shell.done).thenAnswer((_) => shellDone.future);
        when(shell.close).thenAnswer((_) {});

        await session.getShell(
          requestPty: false,
          command: 'monkeymux attach work',
        );
        final emittedShellDone = session.shellDoneStream.first;
        expect(session.resumableShell?.channel, same(shell));

        shellDone.complete();

        await emittedShellDone;
        expect(session.resumableShell, isNull);
        verify(
          () => client.execute(
            _expectedMarkedCommand(session, 'monkeymux attach work'),
          ),
        ).called(1);
        verifyNever(
          () => client.execute(
            _expectedLoginShellCommand(session),
            pty: any(named: 'pty'),
          ),
        );
        await session.closeShell(waitForStreams: false);
      },
    );

    test(
      'gates Kitty graphics by the actual Windows channel transport',
      () async {
        final client = MockSshClient();
        final shell = MockSessionWithChannel();
        when(() => client.remoteVersion)
            .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) async => shell);
        when(() => shell.stdout).thenAnswer((_) => const Stream.empty());
        when(() => shell.stderr).thenAnswer((_) => const Stream.empty());
        when(() => shell.done).thenAnswer((_) => Completer<void>().future);
        final session = _testSession(
          client,
          hostId: 2,
          hostname: 'example.com',
        );

        final terminal = session.getOrCreateTerminal();
        expect(terminal.kittyGraphicsEnabled, isFalse);

        await session.getShell(
          requestPty: false,
          command: 'monkeymux attach test',
        );
        expect(terminal.kittyGraphicsEnabled, isTrue);

        await session.closeShell(waitForStreams: false);
        expect(terminal.kittyGraphicsEnabled, isFalse);
      },
    );

    // MonkeyMux tags each window replay with its window. The terminal keeps
    // its images through a replay of the window it shows (a reopen) and
    // drops them, before the replay's own, for another window.
    test('MonkeyMux replay tags keep or drop the shown images', () async {
      final session = _testSession(MockSshClient());
      final terminal = session.getOrCreateTerminal()..resize(20, 6);
      int anchors() => [
        for (var row = 0; row < terminal.mainBuffer.lines.length; row++)
          ...terminal.mainBuffer.graphics.physicalPlacementAnchorsInLine(
            terminal.mainBuffer.lines[row],
          ),
      ].length;
      String tag(String window) =>
          '\x1b]$monkeyMuxReplayWindowOsc;window=srv:$window\x1b\\';
      final pixel = base64.encode([0, 0, 0]);

      terminal
        ..write(tag('@1'))
        ..write('\x1b_Ga=T,f=24,s=1,v=1,i=1,c=2,r=1,C=1,q=2;$pixel\x1b\\');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(anchors(), 1);

      terminal.write(tag('@1'));
      expect(anchors(), 1, reason: 'a reopen of the window shown keeps it');

      terminal.write(tag('@2'));
      expect(anchors(), 0, reason: 'another window drops it');
      expect(terminal.heldImageSignatures(), contains(1));
    });

    // The shell status and exit code are the window's: a replay of another
    // window starts without them, since one without shell integration, or
    // with no exit status yet, sends nothing that would replace them.
    test('MonkeyMux replay tags of another window drop its shell status', () {
      final session = _testSession(MockSshClient());
      final terminal = session.getOrCreateTerminal()..resize(20, 6);
      String tag(String window) =>
          '\x1b]$monkeyMuxReplayWindowOsc;window=srv:$window\x1b\\';

      terminal.write(
        '${tag('@1')}\x1b]133;A\x07\$ \x1b]133;B\x07false\r\n'
        '\x1b]133;C\x07\x1b]133;D;7\x07\x1b]133;A\x07\$ \x1b]133;B\x07vi\r\n'
        '\x1b]133;C\x07',
      );
      expect(session.shellStatus, TerminalShellStatus.runningCommand);
      expect(session.lastExitCode, isNull);
      terminal.write('\x1b]133;D;7\x07');
      expect(session.lastExitCode, 7);

      terminal.write(tag('@1'));
      expect(session.shellStatus, TerminalShellStatus.prompt);
      expect(session.lastExitCode, 7, reason: 'a reopen keeps them');

      terminal.write('${tag('@2')}plain');
      expect(session.shellStatus, isNull);
      expect(session.lastExitCode, isNull);
    });

    test('returns completed startup commands to a login shell without disconnecting', () async {
      final client = MockSshClient();
      final startupShell = MockSessionWithChannel();
      final loginShell = MockSessionWithChannel();
      final startupStdout = StreamController<Uint8List>();
      final loginStdout = StreamController<Uint8List>();
      final startupDone = Completer<void>();
      final loginDone = Completer<void>();
      final loginOpen = Completer<SSHSession>();
      final executedCommands = <String>[];
      final startupWrites = <List<int>>[];
      final loginWrites = <List<int>>[];
      final session = _testSession(client, hostId: 2, hostname: 'example.com');
      const pty = SSHPtyConfig(width: 120, height: 30);

      when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer((
        invocation,
      ) {
        executedCommands.add(invocation.positionalArguments.single as String);
        return executedCommands.length == 1
            ? Future.value(startupShell)
            : loginOpen.future;
      });
      when(() => startupShell.stdout).thenAnswer((_) => startupStdout.stream);
      when(() => startupShell.stderr).thenAnswer((_) => const Stream.empty());
      when(() => startupShell.done).thenAnswer((_) => startupDone.future);
      when(() => startupShell.write(any())).thenAnswer((invocation) {
        startupWrites.add(
          List<int>.from(invocation.positionalArguments.single as List<int>),
        );
      });
      when(startupShell.close).thenAnswer((_) {});
      when(() => loginShell.stdout).thenAnswer((_) => loginStdout.stream);
      when(() => loginShell.stderr).thenAnswer((_) => const Stream.empty());
      when(() => loginShell.done).thenAnswer((_) => loginDone.future);
      when(() => loginShell.write(any())).thenAnswer((invocation) {
        loginWrites.add(
          List<int>.from(invocation.positionalArguments.single as List<int>),
        );
      });
      when(loginShell.close).thenAnswer((_) {});

      addTearDown(() async {
        await session.closeShell(waitForStreams: false);
        await startupStdout.close();
        await loginStdout.close();
        if (!startupDone.isCompleted) {
          startupDone.complete();
        }
        if (!loginDone.isCompleted) {
          loginDone.complete();
        }
      });

      final openedShell = await session.getShell(
        pty: pty,
        command: 'monkeymux attach work',
        returnToLoginShell: true,
      );
      expect(openedShell, same(startupShell));
      final shellDoneEvents = <void>[];
      final shellDoneSubscription = session.shellDoneStream.listen(
        shellDoneEvents.add,
      );
      addTearDown(shellDoneSubscription.cancel);
      var commandCompletedCount = 0;
      final commandCompletedSubscription = session.shellCommandCompletedStream
          .listen((_) => commandCompletedCount += 1);
      addTearDown(commandCompletedSubscription.cancel);

      startupStdout.add(Uint8List.fromList(utf8.encode('\x1b[?9001h')));
      await pumpEventQueue();
      session.debugFlushPendingTerminalOutput();
      startupDone.complete();
      await untilCalled(
        () => client.execute(
          any(that: contains('COLORTERM=truecolor')),
          pty: pty,
        ),
      );
      session.writeToShell('queued input');
      loginOpen.complete(loginShell);
      final replacementShell = await session.getShell();

      expect(replacementShell, same(loginShell));
      expect(commandCompletedCount, 1);
      expect(shellDoneEvents, isEmpty);
      expect(startupWrites, isEmpty);
      expect(loginWrites.map(utf8.decode), contains('queued input'));
      expect(executedCommands, [
        _expectedMarkedCommand(session, 'monkeymux attach work'),
        _expectedLoginShellCommand(session),
      ]);
      session.writeToShell('live input');
      expect(loginWrites.map(utf8.decode), contains('live input'));

      final loginOutput = Completer<String>();
      final stdoutSubscription = session.shellStdoutStream.listen(
        loginOutput.complete,
      );
      addTearDown(stdoutSubscription.cancel);
      loginStdout.add(Uint8List.fromList(utf8.encode('login prompt')));
      await pumpEventQueue();
      session.debugFlushPendingTerminalOutput();
      expect(await loginOutput.future, 'login prompt');

      loginDone.complete();
      await pumpEventQueue();
      expect(shellDoneEvents, hasLength(1));
    });

    test('sends no kitty clipboard reply owed to a finished command to its login shell', () async {
      final client = MockSshClient();
      final startupShell = MockSessionWithChannel();
      final loginShell = MockSessionWithChannel();
      final startupDone = Completer<void>();
      final loginDone = Completer<void>();
      final loginOpen = Completer<SSHSession>();
      final startupWrites = <String>[];
      final loginWrites = <String>[];
      var executions = 0;
      final session = _testSession(client, hostId: 2, hostname: 'example.com');
      const pty = SSHPtyConfig(width: 120, height: 30);

      when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer(
        (_) =>
            ++executions == 1 ? Future.value(startupShell) : loginOpen.future,
      );
      for (final (shell, done, writes) in [
        (startupShell, startupDone, startupWrites),
        (loginShell, loginDone, loginWrites),
      ]) {
        when(() => shell.stdout).thenAnswer((_) => const Stream.empty());
        when(() => shell.stderr).thenAnswer((_) => const Stream.empty());
        when(() => shell.done).thenAnswer((_) => done.future);
        when(() => shell.write(any())).thenAnswer((invocation) {
          writes.add(
            utf8.decode(invocation.positionalArguments.single as List<int>),
          );
        });
        when(shell.close).thenAnswer((_) {});
      }
      addTearDown(() async {
        await session.closeShell(waitForStreams: false);
        if (!startupDone.isCompleted) startupDone.complete();
        if (!loginDone.isCompleted) loginDone.complete();
      });

      await session.getShell(
        pty: pty,
        command: 'monkeymux attach work',
        returnToLoginShell: true,
      );
      String b64(String value) => base64Encode(utf8.encode(value));
      final platform = _FakeKittyClipboardPlatform()
        ..stored['text/plain'] = utf8.encode('clip');
      final read = Completer<Uint8List?>();
      platform.pendingRead = read.future;
      session
        ..clipboardSharingEnabled = true
        ..localClipboardReadEnabled = true
        ..kittyClipboard.platform = platform
        ..debugHandlePrivateOsc('5522', ['type=read:id=r', b64('text/plain')]);
      await pumpEventQueue();

      // The attach ends; the read finishes while the login shell opens.
      startupDone.complete();
      await untilCalled(
        () => client.execute(
          any(that: contains('COLORTERM=truecolor')),
          pty: pty,
        ),
      );
      read.complete(utf8.encode('secret'));
      await session.kittyClipboard.idle;
      loginOpen.complete(loginShell);
      expect(await session.getShell(), same(loginShell));
      expect(startupWrites, isEmpty);
      expect(loginWrites, isEmpty);

      // The login shell's own requests are answered.
      session.debugHandlePrivateOsc('5522', [
        'type=read:id=n',
        b64('text/plain'),
      ]);
      await session.kittyClipboard.idle;
      expect(loginWrites.join(), contains(b64('clip')));
    });

    test(
      'a login shell after a finished command starts in replace mode',
      () async {
        final client = MockSshClient();
        final startupShell = MockSessionWithChannel();
        final loginShell = MockSessionWithChannel();
        final startupOutput = StreamController<Uint8List>();
        final startupDone = Completer<void>();
        final loginDone = Completer<void>();
        final loginOpen = Completer<SSHSession>();
        var executions = 0;
        final session = _testSession(
          client,
          hostId: 2,
          hostname: 'example.com',
        );
        const pty = SSHPtyConfig(width: 120, height: 30);

        when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer(
          (_) =>
              ++executions == 1 ? Future.value(startupShell) : loginOpen.future,
        );
        when(() => startupShell.stdout).thenAnswer((_) => startupOutput.stream);
        when(() => loginShell.stdout).thenAnswer((_) => const Stream.empty());
        for (final (shell, done) in [
          (startupShell, startupDone),
          (loginShell, loginDone),
        ]) {
          when(() => shell.stderr).thenAnswer((_) => const Stream.empty());
          when(() => shell.done).thenAnswer((_) => done.future);
          when(() => shell.write(any())).thenAnswer((_) {});
          when(shell.close).thenAnswer((_) {});
        }
        addTearDown(() async {
          await session.closeShell(waitForStreams: false);
          await startupOutput.close();
          if (!startupDone.isCompleted) startupDone.complete();
          if (!loginDone.isCompleted) loginDone.complete();
        });

        await session.getShell(
          pty: pty,
          command: 'monkeymux attach work',
          returnToLoginShell: true,
        );
        final terminal = session.getOrCreateTerminal();
        startupOutput.add(utf8.encode('\x1b[4h'));
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(terminal.insertMode, isTrue);

        startupDone.complete();
        await untilCalled(
          () => client.execute(
            any(that: contains('COLORTERM=truecolor')),
            pty: pty,
          ),
        );
        loginOpen.complete(loginShell);
        expect(await session.getShell(), same(loginShell));
        expect(terminal.insertMode, isFalse);
      },
    );

    // A MonkeyMux attach the server dropped ends without writing its exit
    // sequences. The login shell that replaces it must not inherit the
    // attach's modes, answers or half-written sequences: zsh echoed the focus
    // report the screen sent on this transition as `^[[O` ahead of its first
    // prompt.
    for (final screenOwnsOutput in [false, true]) {
      test('hands the login shell a terminal the ended command no longer holds'
          '${screenOwnsOutput ? ' (screen output handler)' : ''}', () async {
        final client = MockSshClient();
        final startupShell = MockSessionWithChannel();
        final loginShell = MockSessionWithChannel();
        final startupStdout = StreamController<Uint8List>();
        final loginStdout = StreamController<Uint8List>();
        final startupDone = Completer<void>();
        final loginDone = Completer<void>();
        final loginOpen = Completer<SSHSession>();
        final loginWrites = <List<int>>[];
        final session = _testSession(
          client,
          hostId: 2,
          hostname: 'example.com',
        );
        const pty = SSHPtyConfig(width: 120, height: 30);

        var executeCount = 0;
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((_) {
              executeCount += 1;
              return executeCount == 1
                  ? Future.value(startupShell)
                  : loginOpen.future;
            });
        when(() => startupShell.stdout).thenAnswer((_) => startupStdout.stream);
        when(() => startupShell.stderr).thenAnswer((_) => const Stream.empty());
        when(() => startupShell.done).thenAnswer((_) => startupDone.future);
        when(() => startupShell.write(any())).thenAnswer((_) {});
        when(startupShell.close).thenAnswer((_) {});
        when(() => loginShell.stdout).thenAnswer((_) => loginStdout.stream);
        when(() => loginShell.stderr).thenAnswer((_) => const Stream.empty());
        when(() => loginShell.done).thenAnswer((_) => loginDone.future);
        when(() => loginShell.write(any())).thenAnswer((invocation) {
          loginWrites.add(
            List<int>.from(invocation.positionalArguments.single as List<int>),
          );
        });
        when(loginShell.close).thenAnswer((_) {});

        addTearDown(() async {
          await session.closeShell(waitForStreams: false);
          await startupStdout.close();
          await loginStdout.close();
          if (!startupDone.isCompleted) {
            startupDone.complete();
          }
          if (!loginDone.isCompleted) {
            loginDone.complete();
          }
        });

        await session.getShell(
          pty: pty,
          command: 'monkeymux attach work',
          returnToLoginShell: true,
        );
        final terminal = session.getOrCreateTerminal();
        // Stands in for the screen's handler, whose Enter pacer can hold
        // replies and send them after the login shell has opened.
        final screenOutput = <String>[];
        final screenHandler = screenOutput.add;
        if (screenOwnsOutput) {
          terminal.onOutput = screenHandler;
        }
        var focusModeAtCompletion = true;
        final commandCompletedSubscription = session.shellCommandCompletedStream
            .listen((_) => focusModeAtCompletion = terminal.reportFocusMode);
        addTearDown(commandCompletedSubscription.cancel);

        // The attach's last output: an agent pane's screen and input modes,
        // and a frame cut off by the drop partway through a title. The
        // runtime holds an open synchronized frame until it ends, so its
        // device attributes query (answered by the terminal) and its program
        // status query (answered by the session) are only parsed once the
        // attach is gone.
        startupStdout.add(
          Uint8List.fromList(
            utf8.encode(
              '\x1b[?1049h\x1b[?1004h\x1b[?1002h\x1b[?2004h'
              '\x1b[?2026hagent\x1b[c\x1b]7501;?\x1b\\\x1b]0;agen',
            ),
          ),
        );
        startupDone.complete();
        await untilCalled(
          () => client.execute(
            any(that: contains('COLORTERM=truecolor')),
            pty: pty,
          ),
        );

        expect(focusModeAtCompletion, isFalse);
        expect(terminal.isUsingAltBuffer, isFalse);
        expect(terminal.reportFocusMode, isFalse);
        expect(terminal.mouseMode, MouseMode.none);
        expect(terminal.bracketedPasteMode, isFalse);
        if (screenOwnsOutput) {
          expect(terminal.onOutput, same(screenHandler));
        }
        expect(screenOutput, isEmpty);

        session.writeToShell('typed');
        loginOpen.complete(loginShell);
        expect(await session.getShell(), same(loginShell));
        expect(loginWrites.map(utf8.decode).join(), 'typed');

        loginStdout.add(Uint8List.fromList(utf8.encode('login prompt')));
        await pumpEventQueue();
        session.debugFlushPendingTerminalOutput();
        expect(terminal.buffer.getText(), contains('login prompt'));
      });
    }

    test(
      'falls back to shell request when truecolor bootstrap is rejected',
      () async {
        final client = MockSshClient();
        final shell = MockSessionWithChannel();
        final session = _testSession(
          client,
          hostId: 2,
          hostname: 'example.com',
        );
        const pty = SSHPtyConfig(width: 120, height: 30);

        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenThrow(SSHChannelRequestError('exec request rejected'));
        when(() => client.shell(pty: any(named: 'pty')))
            .thenAnswer((_) async => shell);
        when(() => shell.stdout).thenAnswer((_) => const Stream.empty());
        when(() => shell.stderr).thenAnswer((_) => const Stream.empty());
        when(() => shell.done).thenAnswer((_) => Future<void>.value());

        final result = await session.getShell(pty: pty);

        expect(result, same(shell));
        verify(
          () => client.execute(_expectedLoginShellCommand(session), pty: pty),
        ).called(1);
        verify(() => client.shell(pty: pty)).called(1);
        await session.closeShell(waitForStreams: false);
      },
    );

    test(
      'plain Windows projects open the detected shell at a literal path',
      () async {
        final client = MockSshClient();
        final detection = MockSessionWithChannel();
        final shell = MockSessionWithChannel();
        final session = SshSession(
          connectionId: 1,
          hostId: 1,
          client: client,
          config: const SshConnectionConfig(
            hostname: 'example.com',
            port: 22,
            username: 'demo',
          ),
          project: const HostProject(
            name: 'client',
            directory: "~/dev/O'Brien [1]",
          ),
        );
        when(() => client.remoteVersion)
            .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
        when(() => client.execute(any(), pty: any(named: 'pty'))).thenAnswer(
          (call) async => call.namedArguments[#pty] == null ? detection : shell,
        );
        _stubSessionStreams(detection, stdout: 'pwsh');
        _stubSessionStreams(shell);
        expect(await session.getShell(), same(shell));
        final commands = verify(
          () => client.execute(captureAny(), pty: any(named: 'pty')),
        ).captured.cast<String>();
        final script = decodeEncodedPowerShell(commands.last);
        expect(
          script,
          contains(
            r"Set-Location -LiteralPath ($HOME + '/dev/O''Brien [1]') -ErrorAction Stop",
          ),
        );
        expect(script, endsWith('& pwsh.exe -NoLogo'));
        await session.closeShell(waitForStreams: false);
      },
    );

    test('requests terminal capability env on Windows remotes', () async {
      final client = MockSshClient();
      final shell = MockSessionWithChannel();
      final session = _testSession(client, hostId: 2, hostname: 'example.com');
      const pty = SSHPtyConfig(width: 120, height: 30);
      final terminalCapabilityEnvironment = {
        'COLORTERM': 'truecolor',
        'TERM_PROGRAM': 'kitty',
        'KITTY_WINDOW_ID': '1',
        'FORCE_HYPERLINK': '1',
        'MONKEYSSH_SHELL_TOKEN': session.shellLineageToken,
      };

      when(() => client.remoteVersion)
          .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
      when(
        () => client.shell(
          pty: any(named: 'pty'),
          environment: any(named: 'environment'),
        ),
      ).thenAnswer((_) async => shell);
      _stubSessionStreams(shell);

      expect(session.remoteIsWindows, isTrue);

      final result = await session.getShell(pty: pty);

      expect(result, same(shell));
      final capturedShellArgs = verify(
        () => client.shell(
          pty: captureAny(named: 'pty'),
          environment: captureAny(named: 'environment'),
        ),
      ).captured;
      expect(capturedShellArgs, [pty, terminalCapabilityEnvironment]);
      verifyNever(() => client.execute(any(), pty: any(named: 'pty')));
      await session.closeShell(waitForStreams: false);
    });

    test(
      'falls back to a cmd capability prefix when Windows env is rejected',
      () async {
        final client = MockSshClient();
        final detection = MockSessionWithChannel();
        final shell = MockSessionWithChannel();
        final session = _testSession(
          client,
          hostId: 2,
          hostname: 'example.com',
        );
        const pty = SSHPtyConfig(width: 120, height: 30);

        when(() => client.remoteVersion)
            .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
        when(
          () => client.shell(
            pty: any(named: 'pty'),
            environment: any(named: 'environment'),
          ),
        ).thenThrow(SSHChannelRequestError('env rejected'));
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((invocation) async {
              if (invocation.namedArguments[#pty] == null) {
                return detection;
              }
              return shell;
            });
        _stubSessionStreams(detection, stdout: 'cmd');
        _stubSessionStreams(shell);

        final result = await session.getShell(pty: pty);

        expect(result, same(shell));
        final commands = verify(
          () => client.execute(captureAny(), pty: any(named: 'pty')),
        ).captured.cast<String>();
        expect(
          commands.last,
          'cmd.exe /d /k "set COLORTERM=truecolor&& '
          'set TERM_PROGRAM=kitty&& '
          'set KITTY_WINDOW_ID=1&& '
          'set FORCE_HYPERLINK=1&& '
          'set MONKEYSSH_SHELL_TOKEN=${session.shellLineageToken}"',
        );
        await session.closeShell(waitForStreams: false);
      },
    );

    test(
      'falls back to a PowerShell capability prefix for PowerShell remotes',
      () async {
        final client = MockSshClient();
        final detection = MockSessionWithChannel();
        final shell = MockSessionWithChannel();
        final session = _testSession(
          client,
          hostId: 2,
          hostname: 'example.com',
        );
        const pty = SSHPtyConfig(width: 120, height: 30);

        when(() => client.remoteVersion)
            .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
        when(
          () => client.shell(
            pty: any(named: 'pty'),
            environment: any(named: 'environment'),
          ),
        ).thenThrow(SSHChannelRequestError('env rejected'));
        when(() => client.execute(any(), pty: any(named: 'pty')))
            .thenAnswer((invocation) async {
              if (invocation.namedArguments[#pty] == null) {
                return detection;
              }
              return shell;
            });
        _stubSessionStreams(detection, stdout: 'powershell');
        _stubSessionStreams(shell);

        final result = await session.getShell(pty: pty);

        expect(result, same(shell));
        final commands = verify(
          () => client.execute(captureAny(), pty: any(named: 'pty')),
        ).captured.cast<String>();
        expect(
          commands.last,
          startsWith('powershell.exe -NoLogo -NoExit -EncodedCommand '),
        );
        expect(
          decodeEncodedPowerShell(commands.last),
          contains(
            r"$env:COLORTERM='truecolor';$env:TERM_PROGRAM='kitty';"
            r"$env:KITTY_WINDOW_ID='1';$env:FORCE_HYPERLINK='1';"
            "\$env:MONKEYSSH_SHELL_TOKEN='${session.shellLineageToken}'",
          ),
        );
        await session.closeShell(waitForStreams: false);
      },
    );

    test('retries transient SFTP channel open failures', () async {
      final client = MockSshClient();
      final sftp = MockSftpClient();
      final session = _testSession(
        client,
        connectionId: 11,
        hostId: 2,
        hostname: 'example.com',
      );
      var openAttempts = 0;

      when(client.sftp).thenAnswer((_) {
        openAttempts++;
        if (openAttempts == 1) {
          return Future<SftpClient>.error(
            SSHChannelOpenError(2, 'open failed'),
          );
        }
        return Future.value(sftp);
      });

      await expectLater(session.sftp(), completion(same(sftp)));
      expect(openAttempts, 2);
    });

    test('discarding SFTP consumes close errors after disconnect', () async {
      final client = MockSshClient();
      final sftp = MockSftpClient();
      final session = _testSession(
        client,
        connectionId: 11,
        hostId: 2,
        hostname: 'example.com',
      );

      when(client.sftp).thenAnswer((_) async => sftp);
      when(sftp.close).thenAnswer(
        (_) => Future<void>.error(SSHStateError('Transport is closed')),
      );

      final opened = await session.sftp();
      session.discardSftpClient(opened);
      await pumpEventQueue();

      verify(sftp.close).called(1);
    });

    test('does not retry non-transient SFTP channel open failures', () async {
      final client = MockSshClient();
      final session = _testSession(
        client,
        connectionId: 11,
        hostId: 2,
        hostname: 'example.com',
      );
      var openAttempts = 0;

      when(client.sftp).thenAnswer((_) {
        openAttempts++;
        return Future<SftpClient>.error(
          SSHChannelOpenError(1, 'administratively prohibited'),
        );
      });

      await expectLater(session.sftp(), throwsA(isA<SSHChannelOpenError>()));
      expect(openAttempts, 1);
    });

    test('runs queued exec work against the session connection', () async {
      final client = MockSshClient();
      final session = _testSession(
        client,
        connectionId: 9,
        hostId: 2,
        hostname: 'example.com',
      );
      final completers = List.generate(3, (_) => Completer<int>());
      final started = <int>[];
      final futures = [
        for (var index = 0; index < completers.length; index++)
          session.runQueuedExec(() {
            started.add(index);
            return completers[index].future;
          }),
      ];

      await pumpEventQueue();

      expect(started, [0, 1]);
      expect(activeQueuedSshExecCountForTesting(9), 2);
      expect(pendingQueuedSshExecCountForTesting(9), 1);

      for (var index = 0; index < completers.length; index++) {
        completers[index].complete(index);
      }

      expect(await Future.wait(futures), [0, 1, 2]);
    });

    test('builds preview from the latest non-empty lines', () {
      final terminal = Terminal(maxLines: 100)
        ..write('first line\r\nsecond line\r\n\r\nthird line');

      final preview = SshSession.buildTerminalPreview(terminal, maxLines: 2);

      expect(preview, 'second line\nthird line');
    });

    test('preserves wrapped terminal display rows', () {
      final terminal = Terminal(maxLines: 100)
        ..resize(8, 10)
        ..write('alpha beta gamma delta epsilon');

      final preview = SshSession.buildTerminalPreview(terminal, maxLines: 3);

      expect(preview?.split('\n'), hasLength(3));
    });

    test('builds styled preview cell colors', () {
      final terminal = Terminal(maxLines: 100)
        ..write('\x1b[31mred\x1b[0m normal');

      final preview = SshSession.buildTerminalPreviewSnapshot(terminal);

      expect(preview, isNotNull);
      expect(preview!.plainText, contains('red normal'));
      expect(
        preview.lines.single.cells.getForeground(0) & CellColor.typeMask,
        CellColor.named,
      );
    });

    test('styled preview keeps a contiguous viewport slice', () {
      final terminal = Terminal(maxLines: 100)
        ..resize(80, 20)
        ..write('CLAUDE STALE HEADER')
        ..write('\x1b[15;1Hopencode')
        ..write('\x1b[16;1HAsk anything...')
        ..write('\x1b[17;1HBuild · Big Pickle');

      final preview = SshSession.buildTerminalPreviewSnapshot(
        terminal,
        maxLines: 6,
      );

      expect(preview, isNotNull);
      expect(preview!.plainText, contains('opencode'));
      expect(preview.plainText, contains('Build · Big Pickle'));
      expect(preview.plainText, isNot(contains('CLAUDE STALE HEADER')));
    });

    test('sanitizes control characters and truncates long previews', () {
      final terminal = Terminal(maxLines: 100)
        ..write('prompt> \u0007hello world\r\n')
        ..write(List<String>.filled(80, 'x').join());

      final preview = SshSession.buildTerminalPreview(terminal, maxChars: 40);

      expect(preview, isNotNull);
      expect(preview, isNot(contains('\u0007')));
      expect(preview, startsWith('…'));
      expect(preview, contains('xxxxxxxx'));
    });

    test('clamps invalid preview limits to safe minimums', () {
      final terminal = Terminal(maxLines: 100)..write('alpha\r\nbeta');

      expect(
        SshSession.buildTerminalPreview(terminal, maxLines: 0, maxChars: 4),
        'beta',
      );
      expect(SshSession.buildTerminalPreview(terminal, maxChars: 0), '…');
    });

    test('bounds backward lookback on sparse blank scrollback', () {
      final terminal = Terminal(maxLines: 600)..write('ancient-line');
      for (var i = 0; i < 400; i++) {
        terminal.write('\r\n');
      }

      expect(SshSession.buildTerminalPreview(terminal), isNull);
      expect(
        SshSession.buildTerminalPreview(terminal, maxScanLines: 500),
        'ancient-line',
      );
    });
  });

  group('SshSession terminal output batching', () {
    const monkeyMuxReplayMarker = '\x1b\\\x1b[?1000l\x1b[?1002l\x1b[?1003l';

    Future<
      ({
        Completer<void> done,
        MockSessionWithChannel shell,
        SshSession session,
        StreamController<Uint8List> stderr,
        StreamController<Uint8List> stdout,
        List<List<int>> shellWrites,
      })
    >
    openShell() async {
      final client = MockSshClient();
      final shell = MockSessionWithChannel();
      final stdout = StreamController<Uint8List>();
      final stderr = StreamController<Uint8List>();
      final done = Completer<void>();
      final shellWrites = <List<int>>[];
      final session = _testSession(
        client,
        connectionId: 91,
        hostId: 2,
        hostname: 'example.com',
      );

      when(() => client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async => shell);
      when(() => shell.stdout).thenAnswer((_) => stdout.stream);
      when(() => shell.stderr).thenAnswer((_) => stderr.stream);
      when(() => shell.done).thenAnswer((_) => done.future);
      when(() => shell.write(any())).thenAnswer((invocation) {
        final bytes = invocation.positionalArguments.single as List<int>;
        shellWrites.add(List<int>.from(bytes));
      });

      await session.getShell();
      addTearDown(() async {
        await session.closeShell(waitForStreams: false);
        await stdout.close();
        await stderr.close();
        if (!done.isCompleted) {
          done.complete();
        }
      });
      return (
        done: done,
        shell: shell,
        session: session,
        stderr: stderr,
        stdout: stdout,
        shellWrites: shellWrites,
      );
    }

    String firstLineText(Terminal terminal) => terminal.buffer.lines[0]
        .getText(0, terminal.buffer.viewWidth)
        .trimRight();

    test('passes reverse index through to the buffer unchanged', () async {
      // The vendored buffer keeps lines attached when RI scrolls a region
      // down. Rewriting RI from a cursor model went wrong whenever that model
      // missed a move, such as a save/restore (ESC 7, ESC 8) in the chunk.
      for (final (input, expected) in [
        (
          '\x1b[6;1H\x1b7\x1b[H\x1b8\x1bMX',
          'row0|row1|row2|row3|Xow4|row5|row6|row7',
        ),
        ('\x1b[1;8r\x1b[1;1H\x1bM\x1bM', '||row0|row1|row2|row3|row4|row5'),
        (
          '\x1b[2;6r\x1b[?6h\x1b[1;1H\x1bM',
          'row0||row1|row2|row3|row4|row6|row7',
        ),
      ]) {
        final opened = await openShell();
        final terminal = opened.session.terminal!..resize(20, 8);
        Future<void> feed(String data) async {
          opened.stdout.add(Uint8List.fromList(utf8.encode(data)));
          await pumpEventQueue();
          opened.session.debugFlushPendingTerminalOutput();
          await pumpEventQueue();
        }

        await feed(
          [for (var row = 0; row < 8; row++) '\x1b[${row + 1};1Hrow$row']
              .join(),
        );
        await feed(input);

        final lines = terminal.buffer.lines.toList();
        final reason = input.replaceAll('\x1b', 'ESC');
        expect(
          [
            for (final line in lines.sublist(lines.length - 8))
              line.getText().trim(),
          ].join('|'),
          expected,
          reason: reason,
        );
        expect(
          lines.map((line) => line.attached),
          everyElement(isTrue),
          reason: reason,
        );
      }
    });

    test('answers Kitty capabilities and iTerm2 cell-size reports', () async {
      final opened = await openShell();
      opened.session
        ..updateTerminalWindowMetrics(
          columns: 80,
          rows: 24,
          pixelWidth: 640,
          pixelHeight: 408,
        )
        ..debugHandlePrivateOsc('99', const ['i=query:p=?'])
        ..debugHandlePrivateOsc('1337', const ['ReportCellSize']);

      expect(
        utf8.decode(opened.shellWrites[0]),
        '\x1b]99;i=query:p=?;a=focus,report:o=always:p=title,body:'
        's=system,silent:u=0,1,2:w=1\x1b\\',
      );
      expect(
        utf8.decode(opened.shellWrites[1]),
        '\x1b]1337;ReportCellSize=17.00;8.00\x1b\\',
      );
    });

    test('clipboard suspension drops reads across a window handoff', () async {
      final opened = await openShell();
      final platform = _FakeKittyClipboardPlatform()
        ..stored['text/plain'] = utf8.encode('before');
      final kittyRead = Completer<Uint8List?>();
      platform.pendingRead = kittyRead.future;
      final oscRead = Completer<Map<String, String>>();
      final calls = <String>[];
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            ..setMockMethodCallHandler(SystemChannels.platform, (call) async {
              calls.add(call.method);
              return call.method == 'Clipboard.getData' ? oscRead.future : null;
            });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      final read = ['type=read:id=r', base64Encode(utf8.encode('text/plain'))];
      opened.session
        ..kittyClipboard.platform = platform
        ..clipboardSharingEnabled = true
        ..localClipboardReadEnabled = true
        ..debugHandlePrivateOsc('52', const ['c', '?'])
        ..debugHandlePrivateOsc('5522', read);
      await pumpEventQueue();
      expect(platform.pendingRead, isNull);
      expect(calls, ['Clipboard.getData']);

      opened.session
        ..clipboardAccessSuspended = true
        ..debugHandlePrivateOsc('52', const ['c', '?'])
        ..debugHandlePrivateOsc('52', const ['c', ''])
        ..debugHandlePrivateOsc('5522', read)
        ..clipboardAccessSuspended = false;
      oscRead.complete({'text': 'before'});
      kittyRead.complete(utf8.encode('before'));
      await opened.session.kittyClipboard.idle;
      await pumpEventQueue();
      expect(calls, ['Clipboard.getData']);
      expect(opened.shellWrites, isEmpty);
    });

    test(
      'answers kitty clipboard requests under the OSC 52 settings',
      () async {
        final opened = await openShell();
        final platform = _FakeKittyClipboardPlatform();
        String b64(String value) => base64Encode(utf8.encode(value));
        opened.session
          ..kittyClipboard.platform = platform
          ..debugHandlePrivateOsc('5522', ['type=read:id=r', b64('text/plain')])
          ..debugHandlePrivateOsc('5522', const ['type=write:id=w']);
        await opened.session.kittyClipboard.idle;
        expect(opened.shellWrites.map(utf8.decode), [
          '\x1b]5522;type=read:status=EPERM:id=r\x1b\\',
          '\x1b]5522;type=write:status=EPERM:id=w\x1b\\',
        ]);

        opened.shellWrites.clear();
        opened.session
          ..clipboardSharingEnabled = true
          ..debugHandlePrivateOsc('5522', const ['type=write:id=w'])
          ..debugHandlePrivateOsc('5522', [
            'type=wdata:mime=${b64('text/plain')}',
            b64('copied'),
          ])
          ..debugHandlePrivateOsc('5522', const ['type=wdata']);
        await opened.session.kittyClipboard.idle;
        expect(
          utf8.decode(opened.shellWrites.single),
          '\x1b]5522;type=write:status=DONE:id=w\x1b\\',
        );
        expect(utf8.decode(platform.stored['text/plain']!), 'copied');
      },
    );

    test('answers OSC 7501 feature detection only in a plain shell', () async {
      final opened = await openShell();
      opened.session.debugHandlePrivateOsc('7501', const ['?']);

      expect(utf8.decode(opened.shellWrites.single), '\x1b]7501;?\x1b\\');

      // MonkeyMux answers for its windows, and tmux never forwards the query.
      opened.session
        ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
        ..debugHandlePrivateOsc('7501', const ['?']);
      expect(opened.shellWrites, hasLength(1));
    });

    test('applies mixed OSC 4 setters before answering queries', () async {
      final opened = await openShell();
      opened.session
        ..terminalTheme = monkey_themes.TerminalThemes.defaultLightTheme
        ..debugHandlePrivateOsc('4', const ['1', '#123456', '1', '?']);

      expect(opened.session.terminalTheme?.red, const Color(0xFF123456));
      expect(
        utf8.decode(opened.shellWrites.single),
        '\x1b]4;1;rgb:1212/3434/5656\x1b\\',
      );
    });

    test(
      'tracks Kitty alive state and keeps activation separate from close',
      () async {
        final opened = await openShell();
        const request = TerminalNotificationRequest(
          body: 'Ready',
          identifier: 'build',
          reportsActivation: true,
          reportsClose: true,
        );

        opened.session
          ..markTerminalNotificationPresented(request)
          ..debugHandlePrivateOsc('99', const ['i=query:p=alive']);
        expect(
          utf8.decode(opened.shellWrites[0]),
          '\x1b]99;i=build:p=close;untracked\x1b\\',
        );
        expect(
          utf8.decode(opened.shellWrites[1]),
          '\x1b]99;i=query:p=alive;build\x1b\\',
        );

        opened.session
          ..handleTerminalNotificationActivated(
            'build',
            reportsActivation: true,
          )
          ..debugHandlePrivateOsc('99', const ['i=after:p=alive']);
        expect(utf8.decode(opened.shellWrites[2]), '\x1b]99;i=build;\x1b\\');
        expect(
          utf8.decode(opened.shellWrites[3]),
          '\x1b]99;i=after:p=alive;\x1b\\',
        );
      },
    );

    test(
      'shell reset clears active progress and notifies metadata once',
      () async {
        final shell = await openShell();
        final session = shell.session;
        var metadataChanges = 0;
        session
          ..addMetadataListener(() => metadataChanges += 1)
          ..debugHandlePrivateOsc('9', ['4', '1', '50']);
        expect(metadataChanges, 1);

        await session.closeShell(waitForStreams: false);

        expect(session.terminalProgress, isNull);
        expect(metadataChanges, 2);
      },
    );

    test('coalesces burst stdout into one terminal write per frame', () async {
      final shell = await openShell();
      // Hold coalesced output deterministically: with a long flush interval the
      // auto-flush timer cannot fire while we assert the burst is still
      // buffered, so this no longer races the 8ms production interval against a
      // slow `pumpEventQueue` on a loaded machine.
      final session = shell.session
        ..debugTerminalOutputFlushInterval = const Duration(minutes: 5);
      final terminal = session.terminal!;
      final stdoutEvents = <String>[];
      final stdoutSubscription = session.shellStdoutStream.listen(
        stdoutEvents.add,
      );
      addTearDown(stdoutSubscription.cancel);

      var terminalNotifications = 0;
      terminal.addListener(() => terminalNotifications += 1);

      shell.stdout
        ..add(Uint8List.fromList(utf8.encode('hello ')))
        ..add(Uint8List.fromList(utf8.encode('world')));
      await pumpEventQueue();

      // Both chunks are buffered but not yet written to the terminal.
      expect(firstLineText(terminal), isNot(contains('hello')));
      expect(stdoutEvents, isEmpty);
      expect(terminalNotifications, 0);

      // Flush deterministically instead of waiting on the real coalesce timer;
      // the burst must coalesce into a single terminal write and stdout event.
      session.debugFlushPendingTerminalOutput();
      await pumpEventQueue();

      expect(firstLineText(terminal), 'hello world');
      expect(stdoutEvents, ['hello world']);
      expect(terminalNotifications, 1);
    });

    test('a terminal on screen stays live while nobody touches it', () async {
      final level = UserEngagementMonitor.instance.level;
      addTearDown(() => level.value = UserEngagement.interacting);
      final shell = await openShell();
      final session = shell.session;
      final terminal = session.terminal!;
      var repaints = 0;
      terminal.addListener(() => repaints += 1);

      level.value = UserEngagement.watching;
      for (var i = 0; i < 20; i++) {
        shell.stdout.add(Uint8List.fromList(utf8.encode('\rspin $i')));
        await _waitUntil(() => firstLineText(terminal) == 'spin $i');
        expect(repaints, i + 1);
      }

      // Off screen, output is parsed at once but drawn on return.
      level.value = UserEngagement.away;
      for (var i = 20; i < 30; i++) {
        shell.stdout.add(Uint8List.fromList(utf8.encode('\rspin $i')));
        await _waitUntil(() => firstLineText(terminal) == 'spin $i');
      }
      expect(repaints, 20);
      session.debugFlushPendingTerminalOutput();
      level.value = UserEngagement.interacting;
      expect(repaints, 21);
    });

    test('a hidden terminal draws in batches until it is shown', () async {
      final shell = await openShell();
      final session = shell.session;
      final terminal = session.terminal!;
      var repaints = 0;
      terminal.addListener(() => repaints += 1);

      session.terminalViewHidden = true;
      for (var i = 0; i < 5; i++) {
        shell.stdout.add(Uint8List.fromList(utf8.encode('\rspin $i')));
        await Future<void>.delayed(const Duration(milliseconds: 5));
        session.debugFlushPendingTerminalOutput();
      }
      await _waitUntil(() => firstLineText(terminal) == 'spin 4');
      expect(repaints, 1);
      session.terminalViewHidden = false;
      expect(repaints, 2);
    });

    test(
      'native viewport drops hidden terminal replay until restored',
      () async {
        final shell = await openShell();
        final session = shell.session
          ..debugTerminalOutputFlushInterval = const Duration(minutes: 5)
          ..setTerminalParsingPaused(paused: true);
        final terminal = session.terminal!;

        shell.stdout.add(
          Uint8List.fromList(utf8.encode('hidden terminal replay')),
        );
        await pumpEventQueue();
        session.debugFlushPendingTerminalOutput();
        await pumpEventQueue();
        expect(firstLineText(terminal), isEmpty);

        // The dropped output had no replay after it, so the terminal is stale.
        expect(session.setTerminalParsingPaused(paused: false), isTrue);
        shell.stdout.add(
          Uint8List.fromList(utf8.encode('visible after restore')),
        );
        await pumpEventQueue();
        session.debugFlushPendingTerminalOutput();
        await pumpEventQueue();

        expect(firstLineText(terminal), 'visible after restore');
      },
    );

    test(
      'a chat can leave a split terminal query for another device',
      () async {
        final shell = await openShell();
        final session = shell.session
          ..debugTerminalOutputFlushInterval = const Duration(minutes: 5);
        shell.stdout.add(Uint8List.fromList(utf8.encode('\x1b[1')));
        await pumpEventQueue();
        session
          ..debugFlushPendingTerminalOutput()
          ..setTerminalParsingPaused(paused: true);
        // Only the other terminal sees the rest of the query. No bytes
        // arrive here during the pause or before the replay is available.
        final needsReplay = session.setTerminalParsingPaused(paused: false);
        shell.stdout.add(Uint8List.fromList(utf8.encode('abc')));
        await pumpEventQueue();
        session.debugFlushPendingTerminalOutput();
        expect(firstLineText(session.terminal!), 'abc');
        expect(needsReplay, isTrue);
      },
    );

    for (final phase in ['queued', 'synchronized', 'in flight']) {
      test(
        'opening chat answers one $phase window query without painting',
        () async {
          final shell = await openShell();
          final session = shell.session
            ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
            ..updateTerminalWindowMetrics(
              columns: 80,
              rows: 24,
              pixelWidth: 800,
              pixelHeight: 480,
            )
            ..debugTerminalOutputFlushInterval = const Duration(minutes: 5);
          Future<void> receive(String data) async {
            shell.stdout.add(Uint8List.fromList(utf8.encode(data)));
            await pumpEventQueue();
          }

          if (phase == 'queued') {
            await receive('hidden\x1b[14t');
          } else if (phase == 'synchronized') {
            await receive('\x1b[?2026hhidden\x1b[14t');
            session.debugFlushPendingTerminalOutput();
          }
          session.setTerminalParsingPaused(paused: true);
          if (phase == 'in flight') {
            await receive('hidden\x1b[1');
            session.debugFlushPendingTerminalOutput();
            await receive('4t');
          }
          session.debugFlushPendingTerminalOutput();
          expect(firstLineText(session.terminal!), isEmpty);
          expect(shell.shellWrites.map(utf8.decode), ['\x1b[4;480;800t']);
          expect(session.setTerminalParsingPaused(paused: false), isTrue);
          await receive('abc');
          session.debugFlushPendingTerminalOutput();
          expect(firstLineText(session.terminal!), 'abc');
          expect(shell.shellWrites, hasLength(1));
        },
      );
    }

    test('resuming reports output only when some was dropped', () async {
      final shell = await openShell();
      final session = shell.session
        ..debugTerminalOutputFlushInterval = const Duration(minutes: 5)
        ..setTerminalParsingPaused(paused: true);
      expect(session.setTerminalParsingPaused(paused: false), isFalse);

      session.setTerminalParsingPaused(paused: true);
      shell.stdout.add(Uint8List.fromList(utf8.encode('dropped')));
      await pumpEventQueue();
      session.debugFlushPendingTerminalOutput();
      expect(session.setTerminalParsingPaused(paused: false), isTrue);
      // Each pause starts clean, and resuming twice reports nothing.
      expect(session.setTerminalParsingPaused(paused: false), isFalse);
      session.setTerminalParsingPaused(paused: true);
      expect(session.setTerminalParsingPaused(paused: false), isFalse);
    });

    test('coalesces split MonkeyMux active-window replay chunks', () async {
      final shell = await openShell();
      final session = shell.session;
      final terminal = session.terminal!;
      // The hold assertions run in real time. The replay flushes after the
      // quiet period or the maximum hold, whichever comes first, so both are
      // out of reach here: a loaded machine can stall longer than either
      // default between two event-loop turns.
      session
        ..debugMonkeyMuxReplayCoalesceQuietPeriod = const Duration(hours: 1)
        ..debugMonkeyMuxReplayCoalesceMaxHold = const Duration(hours: 1);
      final stdoutEvents = <String>[];
      final stdoutSubscription = session.shellStdoutStream.listen(
        stdoutEvents.add,
      );
      addTearDown(stdoutSubscription.cancel);

      var terminalNotifications = 0;
      terminal.addListener(() => terminalNotifications += 1);

      // Writing only a partial replay marker must start coalescing and hold
      // the output.
      shell.stdout.add(
        Uint8List.fromList(utf8.encode(monkeyMuxReplayMarker.substring(0, 12))),
      );
      await pumpEventQueue();

      expect(firstLineText(terminal), isEmpty);
      expect(stdoutEvents, isEmpty);
      expect(terminalNotifications, 0);

      shell.stdout
        ..add(
          Uint8List.fromList(utf8.encode(monkeyMuxReplayMarker.substring(12))),
        )
        ..add(Uint8List.fromList(utf8.encode('coalesced ')));
      await pumpEventQueue();

      expect(firstLineText(terminal), isEmpty);
      expect(stdoutEvents, isEmpty);
      expect(terminalNotifications, 0);

      // The next chunk re-arms the timer with a short quiet period, so the
      // buffered chunks flush together as one coalesced write.
      session.debugMonkeyMuxReplayCoalesceQuietPeriod = const Duration(
        milliseconds: 10,
      );
      shell.stdout.add(Uint8List.fromList(utf8.encode('replay')));
      await _waitUntil(() => firstLineText(terminal) == 'coalesced replay');

      expect(stdoutEvents.join(), contains('coalesced replay'));
      expect(terminalNotifications, 1);
    });

    test('spreads a large active-window replay across frames instead of one '
        'blocking write', () async {
      final shell = await openShell();
      final session = shell.session;
      final terminal = session.terminal!;

      var terminalWrites = 0;
      terminal.addListener(() => terminalWrites += 1);

      // A Copilot window full of content replays far more than one frame's
      // parse budget at once. The adapt/parse/control-query pipeline must run
      // on bounded slices so no single synchronous turn blocks the UI thread.
      final builder = StringBuffer(monkeyMuxReplayMarker);
      for (var i = 0; i < 20000; i++) {
        builder.write('line $i is part of a very large replay payload\r\n');
      }
      const finalMarker = 'REPLAY_COMPLETE_20000';
      builder.write(finalMarker);
      final replay = builder.toString();
      expect(replay.length, greaterThan(512 * 1024));

      shell.stdout.add(Uint8List.fromList(utf8.encode(replay)));
      await pumpEventQueue();

      // Past the coalesce quiet period the replay is drained over several
      // bounded writes rather than one blocking call, but completes quickly.
      await _waitUntil(() {
        for (
          var row = terminal.buffer.height - terminal.viewHeight;
          row < terminal.buffer.height;
          row++
        ) {
          if (terminal.buffer.lines[row].getText().contains(finalMarker)) {
            return true;
          }
        }
        return false;
      });
      expect(terminalWrites, greaterThan(1));
      expect(firstLineText(terminal), startsWith('line '));
      expect(firstLineText(terminal), endsWith('large replay payload'));
    });

    test('flushes a continuously-streaming window within the coalesce '
        'deadline instead of starving', () async {
      final shell = await openShell();
      final session = shell.session;
      final terminal = session.terminal!;

      final sw = Stopwatch()..start();
      var firstChangeAtMs = -1;
      terminal.addListener(() {
        if (firstChangeAtMs < 0) {
          firstChangeAtMs = sw.elapsedMilliseconds;
        }
      });

      // Begin the active-window replay, then keep streaming chunks with gaps
      // shorter than the 24ms quiet period — exactly how a large image/content
      // replay arrives over the network. The debounce keeps resetting, so
      // without a hard deadline the content would never render until the whole
      // replay finishes downloading (the window stays blank). The max-hold must
      // flush it mid-stream so content appears promptly.
      shell.stdout.add(
        Uint8List.fromList(utf8.encode('${monkeyMuxReplayMarker}busy 0 ')),
      );
      for (var i = 1; i <= 25; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 16));
        shell.stdout.add(Uint8List.fromList(utf8.encode('busy $i ')));
        await pumpEventQueue();
      }

      // Streaming ran ~400ms; the batch must have flushed near the 64ms
      // deadline, well before output stopped.
      expect(firstChangeAtMs, greaterThanOrEqualTo(0));
      expect(firstChangeAtMs, lessThan(250));
      expect(firstLineText(terminal), startsWith('busy 0'));
    });

    test('flushes terminal theme OSC queries without frame delay', () async {
      final shell = await openShell();
      final session = shell.session;
      final terminal = session.terminal!;
      session.terminalTheme = monkey_themes.TerminalThemes.defaultLightTheme;

      shell.stdout.add(Uint8List.fromList(utf8.encode('\x1b]11;?\x1b\\')));
      await pumpEventQueue();

      expect(firstLineText(terminal), isEmpty);
      expect(
        utf8.decode(shell.shellWrites.expand((chunk) => chunk).toList()),
        buildTerminalThemeOscResponse(
          theme: monkey_themes.TerminalThemes.defaultLightTheme,
          code: '11',
          args: const ['?'],
        ),
      );
    });

    test(
      'win32-encodes theme OSC answers while ConPTY win32-input-mode is on',
      () async {
        final shell = await openShell();
        shell.session.terminalTheme =
            monkey_themes.TerminalThemes.defaultLightTheme;

        shell.stdout.add(
          Uint8List.fromList(utf8.encode('\x1b[?9001h\x1b]11;?\x1b\\')),
        );
        await pumpEventQueue();

        final response = buildTerminalThemeOscResponse(
          theme: monkey_themes.TerminalThemes.defaultLightTheme,
          code: '11',
          args: const ['?'],
        )!;
        expect(
          utf8.decode(shell.shellWrites.expand((chunk) => chunk).toList()),
          response.codeUnits.map((unit) => '\x1b[0;0;$unit;1;0;1_').join(),
        );
      },
    );

    test(
      'answers theme OSC queries raw again after win32-input-mode is reset',
      () async {
        final shell = await openShell();
        shell.session.terminalTheme =
            monkey_themes.TerminalThemes.defaultLightTheme;

        shell.stdout.add(
          Uint8List.fromList(
            utf8.encode('\x1b[?9001h\x1b[?9001l\x1b]11;?\x1b\\'),
          ),
        );
        await pumpEventQueue();

        expect(
          utf8.decode(shell.shellWrites.expand((chunk) => chunk).toList()),
          buildTerminalThemeOscResponse(
            theme: monkey_themes.TerminalThemes.defaultLightTheme,
            code: '11',
            args: const ['?'],
          ),
        );
      },
    );

    test('volunteers default color reports once per palette interrogation '
        'under win32-input-mode', () async {
      final shell = await openShell();
      final session = shell.session;
      const theme = monkey_themes.TerminalThemes.defaultLightTheme;
      session.terminalTheme = theme;

      // ConPTY forwards OSC 4 palette queries but consumes the OSC 10/11
      // default-color queries that TUIs send alongside them, so the app
      // must volunteer the defaults with the palette answers.
      shell.stdout.add(
        Uint8List.fromList(
          utf8.encode('\x1b[?9001h\x1b]4;0;?\x1b\\\x1b]4;1;?\x1b\\'),
        ),
      );
      await pumpEventQueue();

      String decodeWin32KeyEvents(String data) => data.replaceAllMapped(
        RegExp(r'\x1b\[0;0;(\d+);1;0;1_'),
        (match) => String.fromCharCode(int.parse(match.group(1)!)),
      );

      final written = decodeWin32KeyEvents(
        utf8.decode(shell.shellWrites.expand((chunk) => chunk).toList()),
      );
      final defaults = buildTerminalThemeDefaultColorReports(theme);
      expect(
        written,
        contains(
          buildTerminalThemeOscResponse(
            theme: theme,
            code: '4',
            args: const ['0', '?'],
          ),
        ),
      );
      expect(
        written,
        contains(
          buildTerminalThemeOscResponse(
            theme: theme,
            code: '4',
            args: const ['1', '?'],
          ),
        ),
      );
      expect(
        RegExp(RegExp.escape(defaults)).allMatches(written).length,
        1,
        reason: 'defaults volunteered once per interrogation burst',
      );
    });

    test(
      'does not volunteer default color reports without win32-input-mode',
      () async {
        final shell = await openShell();
        final session = shell.session;
        const theme = monkey_themes.TerminalThemes.defaultLightTheme;
        session.terminalTheme = theme;

        shell.stdout.add(Uint8List.fromList(utf8.encode('\x1b]4;0;?\x1b\\')));
        await pumpEventQueue();

        expect(
          utf8.decode(shell.shellWrites.expand((chunk) => chunk).toList()),
          buildTerminalThemeOscResponse(
            theme: theme,
            code: '4',
            args: const ['0', '?'],
          ),
        );
      },
    );

    test(
      'win32-encodes synthetic OSC reports sent through terminal output',
      () async {
        final shell = await openShell();
        final session = shell.session;
        const theme = monkey_themes.TerminalThemes.defaultLightTheme;
        session.terminalTheme = theme;
        final terminal = session.terminal!;

        shell.stdout.add(Uint8List.fromList(utf8.encode('\x1b[?9001h')));
        await pumpEventQueue();
        shell.shellWrites.clear();

        final report = buildTerminalThemeOscResponse(
          theme: theme,
          code: '11',
          args: const ['?'],
        )!;
        terminal.onOutput!.call('${report}typed');
        await pumpEventQueue();

        expect(
          utf8.decode(shell.shellWrites.expand((chunk) => chunk).toList()),
          '${report.codeUnits.map((unit) => '\x1b[0;0;$unit;1;0;1_').join()}'
          'typed',
        );
      },
    );

    test(
      'win32-encodes a bare Escape keystroke while ConPTY requested the mode',
      () async {
        final shell = await openShell();
        final terminal = shell.session.terminal!;

        shell.stdout.add(Uint8List.fromList(utf8.encode('\x1b[?9001h')));
        await pumpEventQueue();
        shell.shellWrites.clear();

        terminal.keyInput(TerminalKey.escape);
        await pumpEventQueue();

        expect(
          utf8.decode(shell.shellWrites.expand((chunk) => chunk).toList()),
          '\x1b[27;1;27;1;0;1_\x1b[27;1;27;0;0;1_',
        );
      },
    );

    test(
      'sends a bare Escape keystroke raw without win32-input-mode',
      () async {
        final shell = await openShell();
        final terminal = shell.session.terminal!;
        shell.shellWrites.clear();

        terminal.keyInput(TerminalKey.escape);
        await pumpEventQueue();

        expect(
          utf8.decode(shell.shellWrites.expand((chunk) => chunk).toList()),
          '\x1b',
        );
      },
    );

    test(
      'leaves Escape-prefixed sequences raw under win32-input-mode',
      () async {
        final shell = await openShell();
        final terminal = shell.session.terminal!;

        shell.stdout.add(Uint8List.fromList(utf8.encode('\x1b[?9001h')));
        await pumpEventQueue();
        shell.shellWrites.clear();

        terminal.keyInput(TerminalKey.arrowUp);
        await pumpEventQueue();

        expect(
          utf8.decode(shell.shellWrites.expand((chunk) => chunk).toList()),
          '\x1b[A',
        );
      },
    );

    test(
      'flushes tmux-wrapped terminal theme OSC queries without frame delay',
      () async {
        final shell = await openShell();
        final session = shell.session;
        final terminal = session.terminal!;
        session.terminalTheme = monkey_themes.TerminalThemes.defaultLightTheme;

        shell.stdout.add(
          Uint8List.fromList(
            utf8.encode('\x1bPtmux;\x1b\x1b]11;?\x1b\x1b\\\x1b\\'),
          ),
        );
        await pumpEventQueue();

        expect(firstLineText(terminal), isEmpty);
        expect(
          utf8.decode(shell.shellWrites.expand((chunk) => chunk).toList()),
          buildTerminalThemeOscResponse(
            theme: monkey_themes.TerminalThemes.defaultLightTheme,
            code: '11',
            args: const ['?'],
          ),
        );
      },
    );

    test('flushes pending terminal output before shell done event', () async {
      final shell = await openShell();
      final done = shell.done;
      final session = shell.session;
      final terminal = session.terminal!;
      final lineWhenDone = Completer<String>();
      final doneSubscription = session.shellDoneStream.listen((_) {
        lineWhenDone.complete(firstLineText(terminal));
      });
      addTearDown(doneSubscription.cancel);

      shell.stdout.add(Uint8List.fromList(utf8.encode('final prompt')));
      done.complete();

      expect(await lineWhenDone.future, 'final prompt');
    });

    test(
      'tolerates malformed UTF-8 mid-chunk without dropping subsequent output',
      () async {
        final shell = await openShell();
        final session = shell.session;
        final terminal = session.terminal!;
        final stdoutEvents = <String>[];
        final stdoutErrors = <Object>[];
        final stdoutSubscription = session.shellStdoutStream.listen(
          stdoutEvents.add,
          onError: stdoutErrors.add,
        );
        addTearDown(stdoutSubscription.cancel);

        // Simulate a MonkeyMux replay history that was cut mid-character:
        // the chunk begins with the trailing continuation bytes of "│"
        // (U+2502, 0xE2 0x94 0x82) and is followed by a valid composer
        // border draw. A strict UTF-8 decoder would throw and drop the
        // entire chunk, leaving the border missing until the next resize.
        shell.stdout.add(
          Uint8List.fromList([0x94, 0x82, ...utf8.encode('border')]),
        );
        // Subsequent chunk should still be delivered even after the
        // malformed bytes above.
        shell.stdout.add(Uint8List.fromList(utf8.encode(' ok')));

        // Output is batched on a timer, so wait for the second chunk rather
        // than for a fixed delay that a loaded machine can outlast.
        await _waitUntil(() => stdoutEvents.join().contains(' ok'));

        expect(stdoutErrors, isEmpty);
        final joined = stdoutEvents.join();
        expect(joined, contains('border'));
        expect(joined, contains(' ok'));
        expect(firstLineText(terminal), contains('border'));
        expect(firstLineText(terminal), contains(' ok'));
      },
    );
  });

  group('ActiveSessionsNotifier', () {
    late ProviderContainer container;
    late _FakeActiveSessionsSshService fakeSshService;
    late _RecordingSessionTelemetry telemetry;
    late _DelayedTerminalNotificationService notificationService;
    late List<MethodCall> methodCalls;
    var hostPrefs = const HostNotificationPrefs();
    // Holds every preference read until completed, when set.
    Completer<void>? prefsGate;

    setUp(() {
      fakeSshService = _FakeActiveSessionsSshService();
      telemetry = _RecordingSessionTelemetry();
      notificationService = _DelayedTerminalNotificationService();
      final hostRepository = MockHostRepository();
      when(() => hostRepository.getById(any())).thenAnswer((_) async => null);
      methodCalls = <MethodCall>[];
      BackgroundSshService.debugIsSupportedPlatformOverride = true;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_backgroundSshChannel, (call) async {
            methodCalls.add(call);
            return null;
          });
      container = ProviderContainer(
        overrides: [
          sshServiceProvider.overrideWithValue(fakeSshService),
          telemetryServiceProvider.overrideWithValue(telemetry),
          hostRepositoryProvider.overrideWithValue(hostRepository),
          portForwardRepositoryProvider.overrideWithValue(
            _emptyPortForwardRepository(),
          ),
          localNotificationServiceProvider.overrideWithValue(
            notificationService,
          ),
          terminalNotificationsNotifierProvider.overrideWith(
            _EnabledTerminalNotificationsNotifier.new,
          ),
          hostNotificationPrefsReaderProvider.overrideWithValue((_) async {
            await prefsGate?.future;
            return hostPrefs;
          }),
        ],
      );
    });

    tearDown(() async {
      hostPrefs = const HostNotificationPrefs();
      prefsGate = null;
      BackgroundSshService.debugIsSupportedPlatformOverride = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_backgroundSshChannel, null);
      container.dispose();
    });

    test(
      'reports host-key connection failures separately from authentication',
      () async {
        final sshService = _MockSshService();
        final telemetry = _MockTelemetryService();
        when(() => sshService.sessions).thenReturn({});
        when(() => sshService.allSessions).thenReturn(const []);
        when(
          () => sshService.connectToHost(
            any(),
            onProgress: any(named: 'onProgress'),
            useHostThemeOverrides: any(named: 'useHostThemeOverrides'),
            cancellationToken: any(named: 'cancellationToken'),
          ),
        ).thenAnswer(
          (_) async => const SshConnectionResult(
            success: false,
            error: 'Host key verification failed',
          ),
        );
        when(
          () => telemetry.logConnectionAttempted(
            authMethod: any(named: 'authMethod'),
            usesJumpHost: any(named: 'usesJumpHost'),
          ),
        ).thenAnswer((_) async {});
        when(
          () => telemetry.logConnectionFailed(
            authMethod: any(named: 'authMethod'),
            usesJumpHost: any(named: 'usesJumpHost'),
            duration: any(named: 'duration'),
            failureCategory: any(named: 'failureCategory'),
          ),
        ).thenAnswer((_) async {});
        final failureContainer = ProviderContainer(
          overrides: [
            sshServiceProvider.overrideWithValue(sshService),
            telemetryServiceProvider.overrideWithValue(telemetry),
            hostRepositoryProvider.overrideWithValue(
              container.read(hostRepositoryProvider),
            ),
          ],
        );
        addTearDown(failureContainer.dispose);

        final result = await failureContainer
            .read(activeSessionsProvider.notifier)
            .connect(42);

        expect(result.success, isFalse);
        verify(
          () => telemetry.logConnectionFailed(
            authMethod: 'unknown',
            usesJumpHost: false,
            duration: any(named: 'duration'),
            failureCategory: 'host_key',
          ),
        ).called(1);
      },
    );

    test(
      'a failed link connection does not leave its forwarding hold',
      () async {
        final sshService = _MockSshService();
        final telemetry = _MockTelemetryService();
        when(() => sshService.sessions).thenReturn({});
        when(() => sshService.allSessions).thenReturn(const []);
        when(
          () => sshService.connectToHost(
            any(),
            onProgress: any(named: 'onProgress'),
            useHostThemeOverrides: any(named: 'useHostThemeOverrides'),
            cancellationToken: any(named: 'cancellationToken'),
          ),
        ).thenAnswer(
          (_) async =>
              const SshConnectionResult(success: false, error: 'Timed out'),
        );
        when(
          () => telemetry.logConnectionAttempted(
            authMethod: any(named: 'authMethod'),
            usesJumpHost: any(named: 'usesJumpHost'),
          ),
        ).thenAnswer((_) async {});
        when(
          () => telemetry.logConnectionFailed(
            authMethod: any(named: 'authMethod'),
            usesJumpHost: any(named: 'usesJumpHost'),
            duration: any(named: 'duration'),
            failureCategory: any(named: 'failureCategory'),
          ),
        ).thenAnswer((_) async {});
        final failureContainer = ProviderContainer(
          overrides: [
            sshServiceProvider.overrideWithValue(sshService),
            telemetryServiceProvider.overrideWithValue(telemetry),
            hostRepositoryProvider.overrideWithValue(
              container.read(hostRepositoryProvider),
            ),
          ],
        );
        addTearDown(failureContainer.dispose);
        final notifier = failureContainer.read(activeSessionsProvider.notifier)
          ..holdAutomaticForwardingUntilStarted(42);
        expect(notifier.isAutomaticForwardingHeld(42), isTrue);

        final result = await notifier.connect(42);

        expect(result.success, isFalse);
        // No session took the hold, so a later normal connect must not inherit
        // it with no Start action to release it.
        expect(notifier.isAutomaticForwardingHeld(42), isFalse);
      },
    );

    test(
      'a failed link connection keeps the hold for another attempt in flight',
      () async {
        final sshService = _MockSshService();
        final telemetry = _MockTelemetryService();
        when(() => sshService.sessions).thenReturn({});
        when(() => sshService.allSessions).thenReturn(const []);
        final attempts = <Completer<SshConnectionResult>>[];
        when(
          () => sshService.connectToHost(
            any(),
            onProgress: any(named: 'onProgress'),
            useHostThemeOverrides: any(named: 'useHostThemeOverrides'),
            cancellationToken: any(named: 'cancellationToken'),
          ),
        ).thenAnswer((_) {
          final attempt = Completer<SshConnectionResult>();
          attempts.add(attempt);
          return attempt.future;
        });
        when(
          () => telemetry.logConnectionAttempted(
            authMethod: any(named: 'authMethod'),
            usesJumpHost: any(named: 'usesJumpHost'),
          ),
        ).thenAnswer((_) async {});
        when(
          () => telemetry.logConnectionFailed(
            authMethod: any(named: 'authMethod'),
            usesJumpHost: any(named: 'usesJumpHost'),
            duration: any(named: 'duration'),
            failureCategory: any(named: 'failureCategory'),
          ),
        ).thenAnswer((_) async {});
        final failureContainer = ProviderContainer(
          overrides: [
            sshServiceProvider.overrideWithValue(sshService),
            telemetryServiceProvider.overrideWithValue(telemetry),
            hostRepositoryProvider.overrideWithValue(
              container.read(hostRepositoryProvider),
            ),
          ],
        );
        addTearDown(failureContainer.dispose);
        final notifier = failureContainer.read(activeSessionsProvider.notifier)
          ..holdAutomaticForwardingUntilStarted(42);
        // The same link tapped twice: both attempts share the host's hold.
        final first = notifier.connect(42);
        final second = notifier.connect(42);
        await pumpEventQueue();
        expect(attempts, hasLength(2));

        attempts.first.complete(
          const SshConnectionResult(success: false, error: 'Timed out'),
        );
        expect((await first).success, isFalse);

        // The second attempt may still open a connection the link held.
        expect(notifier.isAutomaticForwardingHeld(42), isTrue);

        attempts.last.complete(
          const SshConnectionResult(success: false, error: 'Timed out'),
        );
        expect((await second).success, isFalse);
        expect(notifier.isAutomaticForwardingHeld(42), isFalse);
      },
    );

    for (final laterChange in [false, true]) {
      testWidgets(
        laterChange
            ? 'publishes a later preview change after a burst'
            : 'publishes a preview burst only once',
        (tester) async {
          final notifier = container.read(activeSessionsProvider.notifier);
          final result = await tester.runAsync(() async {
            final result = await notifier.connect(42);
            await pumpEventQueue();
            return result;
          });
          final session = notifier.getSession(result!.connectionId!)!;
          await tester.pump(const Duration(milliseconds: 300));
          var activeSessionEmissions = 0;
          final activeSub = container.listen(
            activeSessionsProvider,
            (_, _) => activeSessionEmissions++,
          );
          addTearDown(activeSub.close);
          var publications = 0;
          final subscription = container.listen(
            connectionPreviewRevisionForProvider(result.connectionId!),
            (_, _) => publications++,
          );
          addTearDown(subscription.close);

          session
            ..terminalTheme = monkey_themes.TerminalThemes.defaultDarkTheme
            ..terminalTheme = monkey_themes.TerminalThemes.defaultLightTheme;
          await tester.pump(const Duration(milliseconds: 150));
          expect(publications, 1);
          expect(activeSessionEmissions, 0);
          await tester.pump(const Duration(milliseconds: 150));
          expect(publications, 1);
          if (laterChange) {
            session.terminalTheme = null;
            await tester.pump(const Duration(milliseconds: 150));
            expect(publications, 2);
            expect(activeSessionEmissions, 0);
          }
        },
      );
    }

    test(
      'syncBackgroundStatus stops the background service when empty',
      () async {
        final notifier = container.read(activeSessionsProvider.notifier);

        await notifier.syncBackgroundStatus();

        expect(methodCalls, hasLength(1));
        expect(methodCalls.single.method, 'stopService');
      },
    );

    test('serializes terminal notification create before close', () async {
      final notifier = container.read(activeSessionsProvider.notifier);
      final result = await notifier.connect(42, forceNew: true);
      final session = notifier.getSession(result.connectionId!)!;
      final notificationId = buildTerminalNotificationId(
        session.connectionId,
        identifier: 'kitty:ordered',
      );

      session.debugHandlePrivateOsc('99', const ['i=ordered', 'Started']);
      await notificationService.showStarted.future;
      session.debugHandlePrivateOsc('99', const ['i=ordered:p=close']);
      await pumpEventQueue();
      expect(notificationService.calls, ['show-start:$notificationId']);

      notificationService.releaseShow.complete();
      for (
        var attempt = 0;
        attempt < 20 && notificationService.calls.length < 3;
        attempt += 1
      ) {
        await pumpEventQueue();
      }
      expect(notificationService.calls, [
        'show-start:$notificationId',
        'show-finish:$notificationId',
        'clear:$notificationId',
      ]);
    });

    test(
      'coalesces superseded notification operations without reordering',
      () async {
        final notifier = container.read(activeSessionsProvider.notifier);
        final result = await notifier.connect(42, forceNew: true);
        final session = notifier.getSession(result.connectionId!)!;
        final gateId = buildTerminalNotificationId(
          session.connectionId,
          identifier: 'kitty:gate',
        );
        final otherId = buildTerminalNotificationId(
          session.connectionId,
          identifier: 'kitty:other',
        );
        final jobId = buildTerminalNotificationId(
          session.connectionId,
          identifier: 'kitty:job',
        );

        session.debugHandlePrivateOsc('99', const ['i=gate', 'Gate']);
        await notificationService.showStarted.future;
        session
          ..debugHandlePrivateOsc('99', const ['i=job', 'Started'])
          ..debugHandlePrivateOsc('99', const ['i=other', 'Other'])
          ..debugHandlePrivateOsc('99', const ['i=job', 'Updated'])
          ..debugHandlePrivateOsc('99', const ['i=job:p=close']);
        await pumpEventQueue();

        expect(
          notifier.debugTerminalNotificationQueueLength(session.connectionId),
          2,
        );
        notificationService.releaseShow.complete();
        for (
          var attempt = 0;
          attempt < 20 && notificationService.calls.length < 5;
          attempt += 1
        ) {
          await pumpEventQueue();
        }
        expect(notificationService.calls, [
          'show-start:$gateId',
          'show-finish:$gateId',
          'show-start:$otherId',
          'show-finish:$otherId',
          'clear:$jobId',
        ]);
      },
    );

    test('bounds uncoalesced terminal notification backlog', () async {
      final notifier = container.read(activeSessionsProvider.notifier);
      final result = await notifier.connect(42, forceNew: true);
      final session = notifier.getSession(result.connectionId!)!;
      final sendOsc = session.debugHandlePrivateOsc;

      sendOsc('99', const ['i=gate', 'Gate']);
      await notificationService.showStarted.future;
      for (var index = 0; index < 512; index += 1) {
        sendOsc('99', ['', 'Message $index']);
      }
      await pumpEventQueue();

      expect(
        notifier.debugTerminalNotificationQueueLength(session.connectionId),
        notifier.debugTerminalNotificationQueueLimit,
      );
      notificationService.releaseShow.complete();
      await pumpEventQueue();
    });

    test(
      'disconnect drops queued notification work after in-flight show',
      () async {
        final notifier = container.read(activeSessionsProvider.notifier);
        final result = await notifier.connect(42, forceNew: true);
        final connectionId = result.connectionId!;
        final session = notifier.getSession(connectionId)!;
        final gateId = buildTerminalNotificationId(
          connectionId,
          identifier: 'kitty:gate',
        );

        session.debugHandlePrivateOsc('99', const ['i=gate', 'Gate']);
        await notificationService.showStarted.future;
        session.debugHandlePrivateOsc('99', const ['i=stale', 'Stale']);
        await pumpEventQueue();
        await notifier.disconnect(connectionId);
        notificationService.releaseShow.complete();
        for (
          var attempt = 0;
          attempt < 20 && notificationService.calls.length < 3;
          attempt += 1
        ) {
          await pumpEventQueue();
        }

        expect(notificationService.calls, [
          'show-start:$gateId',
          'show-finish:$gateId',
          'clear:$gateId',
        ]);
        expect(notifier.debugTerminalNotificationQueueLength(connectionId), 0);
      },
    );

    test('a notification whose preference read outlives its connection is '
        'not shown', () async {
      final gate = prefsGate = Completer<void>();
      final notifier = container.read(activeSessionsProvider.notifier);
      final result = await notifier.connect(42, forceNew: true);
      final connectionId = result.connectionId!;
      final session = notifier.getSession(connectionId)!;
      notificationService.releaseShow.complete();

      session.debugHandlePrivateOsc('99', const ['i=late', 'Late']);
      await pumpEventQueue();
      await notifier.disconnect(connectionId);
      gate.complete();
      await pumpEventQueue();

      expect(
        notificationService.calls.where((call) => call.startsWith('show')),
        isEmpty,
      );
    });

    test('disconnect clears native timed notifications', () async {
      final notifier = container.read(activeSessionsProvider.notifier);
      final result = await notifier.connect(42, forceNew: true);
      final connectionId = result.connectionId!;
      final session = notifier.getSession(connectionId)!;
      final notificationId = buildTerminalNotificationId(
        connectionId,
        identifier: 'kitty:timed',
      );
      notificationService.releaseShow.complete();

      session.debugHandlePrivateOsc('99', const ['i=timed:w=60000', 'Timed']);
      for (
        var attempt = 0;
        attempt < 20 && notifier.debugTerminalNotificationExpiryTimerCount < 1;
        attempt += 1
      ) {
        await pumpEventQueue();
      }
      expect(notifier.debugTerminalNotificationExpiryTimerCount, 1);

      await notifier.disconnect(connectionId);
      await pumpEventQueue();

      expect(notifier.debugTerminalNotificationExpiryTimerCount, 0);
      expect(notificationService.calls, contains('clear:$notificationId'));
    });

    test('expiry cap clears the oldest native notification', () async {
      final notifier = container.read(activeSessionsProvider.notifier);
      final result = await notifier.connect(42, forceNew: true);
      final connectionId = result.connectionId!;
      final session = notifier.getSession(connectionId)!;
      final limit = notifier.debugTerminalNotificationExpiryLimit;
      notificationService.releaseShow.complete();

      for (var index = 0; index <= limit; index += 1) {
        session.debugHandlePrivateOsc('99', [
          'i=expiry-$index:w=60000',
          'Timed',
        ]);
        final expectedShows = index + 1;
        for (var attempt = 0; attempt < 20; attempt += 1) {
          final completedShows = notificationService.calls
              .where((call) => call.startsWith('show-finish:'))
              .length;
          if (completedShows >= expectedShows) break;
          await pumpEventQueue();
        }
      }

      final oldestId = buildTerminalNotificationId(
        connectionId,
        identifier: 'kitty:expiry-0',
      );
      expect(notifier.debugTerminalNotificationExpiryTimerCount, limit);
      expect(notificationService.calls, contains('clear:$oldestId'));
    });

    test('a mute during the shell notification label lookup prevents delivery', () async {
      final notifier = container.read(activeSessionsProvider.notifier);
      final result = await notifier.connect(42, forceNew: true);
      final session = notifier.getSession(result.connectionId!)!;
      // Finish connection bookkeeping before delaying the notification lookup.
      await pumpEventQueue();
      final lookup = Completer<Host?>();
      final repository = container.read(hostRepositoryProvider);
      clearInteractions(repository);
      when(() => repository.getById(42)).thenAnswer((_) => lookup.future);
      notificationService.releaseShow.complete();

      session.debugHandlePrivateOsc('99', const ['i=late', 'Late']);
      await pumpEventQueue();
      verify(() => repository.getById(42)).called(1);
      hostPrefs = const HostNotificationPrefs().withMuteUntil(
        DateTime.now().add(const Duration(hours: 1)),
      );
      lookup.complete(null);
      await pumpEventQueue();
      expect(
        notificationService.calls.where((c) => c.startsWith('show')),
        isEmpty,
      );
      expect(notifier.debugTerminalNotificationGenerationCount, 0);
    });

    test('a host whose shell notifications are off shows none', () async {
      hostPrefs = const HostNotificationPrefs(shellNotifications: false);
      final notifier = container.read(activeSessionsProvider.notifier);
      final result = await notifier.connect(42, forceNew: true);
      final session = notifier.getSession(result.connectionId!)!;
      notificationService.releaseShow.complete();

      session.debugHandlePrivateOsc('99', const ['i=muted', 'Hidden']);
      for (var attempt = 0; attempt < 20; attempt += 1) {
        await pumpEventQueue();
      }
      expect(
        notificationService.calls.where((call) => call.startsWith('show')),
        isEmpty,
      );

      hostPrefs = const HostNotificationPrefs().withMuteUntil(
        DateTime.now().add(const Duration(hours: 1)),
      );
      session.debugHandlePrivateOsc('99', const ['i=paused', 'Paused']);
      await pumpEventQueue();
      expect(
        notificationService.calls.where((call) => call.startsWith('show')),
        isEmpty,
      );

      hostPrefs = hostPrefs.withMuteUntil(null);
      session.debugHandlePrivateOsc('99', const ['i=shown', 'Shown']);
      for (
        var attempt = 0;
        attempt < 20 &&
            !notificationService.calls.any(
              (call) => call.startsWith('show-finish:'),
            );
        attempt += 1
      ) {
        await pumpEventQueue();
      }
      expect(
        notificationService.calls.where(
          (call) => call.startsWith('show-finish:'),
        ),
        hasLength(1),
      );
    });

    test('disabled updates preserve an existing native expiry', () async {
      final notifier = container.read(activeSessionsProvider.notifier);
      final result = await notifier.connect(42, forceNew: true);
      final session = notifier.getSession(result.connectionId!)!;
      final sendOsc = session.debugHandlePrivateOsc;
      notificationService.releaseShow.complete();

      sendOsc('99', const ['i=timed:w=60000', 'Initial']);
      for (
        var attempt = 0;
        attempt < 20 && notifier.debugTerminalNotificationExpiryTimerCount < 1;
        attempt += 1
      ) {
        await pumpEventQueue();
      }
      final callsBeforeUpdate = List<String>.of(notificationService.calls);
      (container.read(
        terminalNotificationsNotifierProvider.notifier,
      ) as _EnabledTerminalNotificationsNotifier).debugEnabled = false;

      sendOsc('99', const ['i=timed', 'Ignored']);
      await pumpEventQueue();

      expect(notifier.debugTerminalNotificationExpiryTimerCount, 1);
      expect(notificationService.calls, callsBeforeUpdate);
    });

    test('native show and close failures release their generations', () async {
      final reportedErrors = <FlutterErrorDetails>[];
      final previousErrorHandler = FlutterError.onError;
      FlutterError.onError = reportedErrors.add;
      addTearDown(() => FlutterError.onError = previousErrorHandler);
      final notifier = container.read(activeSessionsProvider.notifier);
      final result = await notifier.connect(42, forceNew: true);
      final session = notifier.getSession(result.connectionId!)!;
      notificationService.releaseShow.complete();

      notificationService.throwOnShow = true;
      session.debugHandlePrivateOsc('99', const ['i=show-failure', 'Fail']);
      for (
        var attempt = 0;
        attempt < 20 && reportedErrors.isEmpty;
        attempt += 1
      ) {
        await pumpEventQueue();
      }
      expect(reportedErrors, hasLength(1));
      expect(notifier.debugTerminalNotificationGenerationCount, 0);

      notificationService.throwOnShow = false;
      session.debugHandlePrivateOsc('99', const [
        'i=close-failure:w=60000',
        'Timed',
      ]);
      for (
        var attempt = 0;
        attempt < 20 && notifier.debugTerminalNotificationExpiryTimerCount < 1;
        attempt += 1
      ) {
        await pumpEventQueue();
      }
      notificationService.throwOnClear = true;
      session.debugHandlePrivateOsc('99', const ['i=close-failure:p=close']);
      for (
        var attempt = 0;
        attempt < 20 && reportedErrors.length < 2;
        attempt += 1
      ) {
        await pumpEventQueue();
      }

      expect(reportedErrors, hasLength(2));
      expect(notifier.debugTerminalNotificationGenerationCount, 0);
      expect(notifier.debugTerminalNotificationExpiryTimerCount, 0);
      notificationService.throwOnClear = false;
    });

    test(
      'unidentified notification tap cancels its exact expiry timer',
      () async {
        final notifier = container.read(activeSessionsProvider.notifier);
        final result = await notifier.connect(42, forceNew: true);
        final session = notifier.getSession(result.connectionId!)!;
        notificationService.releaseShow.complete();

        session.debugHandlePrivateOsc('99', const ['w=60000', 'Unidentified']);
        for (
          var attempt = 0;
          attempt < 20 && notificationService.lastPayload == null;
          attempt += 1
        ) {
          await pumpEventQueue();
        }
        final payload = notificationService.lastPayload!;
        expect(payload.notificationIdentifier, isNull);
        expect(payload.platformNotificationId, isNotNull);
        expect(notifier.debugTerminalNotificationExpiryTimerCount, 1);

        notifier.handleTerminalNotificationTap(payload);

        expect(notifier.debugTerminalNotificationExpiryTimerCount, 0);
      },
    );

    test('stale terminal notification tap with mismatched hostId or process generation never notifies another host session', () async {
      final notifier = container.read(activeSessionsProvider.notifier);
      final hostBResult = await notifier.connect(99, forceNew: true);
      final connectionId = hostBResult.connectionId!;
      final hostBSession = notifier.getSession(connectionId)!;
      final writes = <String>[];
      final shell = MockSessionWithChannel();
      when(() => shell.stdout)
          .thenAnswer((_) => const Stream<Uint8List>.empty());
      when(() => shell.stderr)
          .thenAnswer((_) => const Stream<Uint8List>.empty());
      when(() => shell.done).thenAnswer((_) => Completer<void>().future);
      when(() => shell.write(any())).thenAnswer((invocation) {
        final bytes = invocation.positionalArguments.single as Uint8List;
        writes.add(utf8.decode(bytes, allowMalformed: true));
      });
      when(() => hostBSession.client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async => shell);
      hostBSession.getOrCreateTerminal();
      await hostBSession.getShell();
      notificationService.releaseShow.complete();

      // Host B raises its own expiring notification on connectionId.
      hostBSession.debugHandlePrivateOsc('99', const [
        'i=host-b:w=60000:a=report',
        'Host B notice',
      ]);
      for (
        var attempt = 0;
        attempt < 20 && notificationService.lastPayload == null;
        attempt += 1
      ) {
        await pumpEventQueue();
      }
      final hostBPayload = notificationService.lastPayload!;
      expect(hostBPayload.hostId, 99);
      expect(
        hostBPayload.processGeneration,
        currentNotificationProcessGeneration,
      );
      expect(notifier.debugTerminalNotificationExpiryTimerCount, 1);

      // Stale notification for Host A referencing the same connectionId.
      final mismatchedHostPayload = TerminalNotificationPayload(
        hostId: 42,
        connectionId: connectionId,
        platformNotificationId: hostBPayload.platformNotificationId,
        notificationIdentifier: 'host-b',
        reportsActivation: true,
        processGeneration: currentNotificationProcessGeneration,
      );
      notifier.handleTerminalNotificationTap(mismatchedHostPayload);
      expect(writes, isEmpty);
      expect(notifier.debugTerminalNotificationExpiryTimerCount, 1);

      // Stale notification for Host B from an older process generation.
      final staleGenPayload = TerminalNotificationPayload(
        hostId: 99,
        connectionId: connectionId,
        platformNotificationId: hostBPayload.platformNotificationId,
        notificationIdentifier: 'host-b',
        reportsActivation: true,
        processGeneration: 'previous-process-generation',
      );
      notifier.handleTerminalNotificationTap(staleGenPayload);
      expect(writes, isEmpty);
      expect(notifier.debugTerminalNotificationExpiryTimerCount, 1);

      // getSessionForHost enforces both hostId and processGeneration.
      expect(notifier.getSessionForHost(connectionId, hostId: 42), isNull);
      expect(
        notifier.getSessionForHost(
          connectionId,
          hostId: 99,
          processGeneration: 'previous-process-generation',
        ),
        isNull,
      );
      expect(
        notifier.getSessionForHost(
          connectionId,
          hostId: 99,
          processGeneration: currentNotificationProcessGeneration,
        ),
        same(hostBSession),
      );

      // Matching hostId + generation still delivers activation and clears timer.
      notifier.handleTerminalNotificationTap(hostBPayload);
      expect(notifier.debugTerminalNotificationExpiryTimerCount, 0);
      expect(writes, contains('\x1b]99;i=host-b;\x1b\\'));
    });

    test('a notification removed on view cancels its expiry timer', () async {
      final notifier = container.read(activeSessionsProvider.notifier);
      final result = await notifier.connect(42, forceNew: true);
      final session = notifier.getSession(result.connectionId!)!;
      notificationService.releaseShow.complete();

      session.debugHandlePrivateOsc('99', const ['i=viewed:w=60000', 'Seen']);
      for (
        var attempt = 0;
        attempt < 20 && notificationService.lastPayload == null;
        attempt += 1
      ) {
        await pumpEventQueue();
      }
      expect(notifier.debugTerminalNotificationExpiryTimerCount, 1);

      container.read(terminalNotificationViewedHandlerProvider)(
        notificationService.lastPayload!,
      );

      expect(notifier.debugTerminalNotificationExpiryTimerCount, 0);
      expect(notifier.debugTerminalNotificationGenerationCount, 0);
    });

    test(
      'terminal notification stamps the published mux window focus',
      () async {
        when(() => container.read(hostRepositoryProvider).getById(42))
            .thenAnswer((_) async => _automaticForwardHost(enabled: false));
        final notifier = container.read(activeSessionsProvider.notifier);
        final result = await notifier.connect(42, forceNew: true);
        final connectionId = result.connectionId!;
        final session = notifier.getSession(connectionId)!;
        notificationService.releaseShow.complete();
        notifier.updateSessionMuxWindowFocus(
          connectionId,
          sessionName: 'work',
          windowIndex: 3,
          windowId: '@9',
          windowTitle: 'Fix login bug',
          windowSubtitle: 'Claude Code',
        );

        session.debugHandlePrivateOsc('99', const ['w=60000', 'Windowed']);
        for (
          var attempt = 0;
          attempt < 20 && notificationService.lastPayload == null;
          attempt += 1
        ) {
          await pumpEventQueue();
        }
        final payload = notificationService.lastPayload!;
        expect(payload.tmuxSessionName, 'work');
        expect(payload.tmuxWindowIndex, 3);
        expect(payload.tmuxWindowId, '@9');
        // The window title names where the tap lands; the subtitle carries
        // the rest of the route. Neither reaches the payload.
        expect(notificationService.lastTitle, 'Fix login bug');
        expect(
          notificationService.lastSubtitle,
          'Dev Box · work · Claude Code',
        );
        expect(payload.encode(), isNot(contains('Fix login bug')));
        expect(payload.encode(), isNot(contains('Claude Code')));
      },
    );

    test(
      'terminal notification without a mux window is titled by the host',
      () async {
        when(() => container.read(hostRepositoryProvider).getById(42))
            .thenAnswer((_) async => _automaticForwardHost(enabled: false));
        final notifier = container.read(activeSessionsProvider.notifier);
        final result = await notifier.connect(42, forceNew: true);
        final session = notifier.getSession(result.connectionId!)!;
        notificationService.releaseShow.complete();

        session.debugHandlePrivateOsc('99', const ['w=60000', 'Plain']);
        for (
          var attempt = 0;
          attempt < 20 && notificationService.lastPayload == null;
          attempt += 1
        ) {
          await pumpEventQueue();
        }
        expect(notificationService.lastTitle, 'Dev Box');
        expect(notificationService.lastSubtitle, isNull);
      },
    );

    test(
      'queued terminal notification keeps its enqueue-time mux window',
      () async {
        final notifier = container.read(activeSessionsProvider.notifier);
        final result = await notifier.connect(42, forceNew: true);
        final connectionId = result.connectionId!;
        final session = notifier.getSession(connectionId)!;
        notifier.updateSessionMuxWindowFocus(
          connectionId,
          sessionName: 'work',
          windowIndex: 3,
          windowId: '@9',
        );

        // The first notification occupies the presenter while the second
        // waits in the queue.
        session.debugHandlePrivateOsc('99', const ['i=first:w=60000', 'First']);
        for (
          var attempt = 0;
          attempt < 20 && !notificationService.showStarted.isCompleted;
          attempt += 1
        ) {
          await pumpEventQueue();
        }
        session.debugHandlePrivateOsc('99', const [
          'i=second:w=60000',
          'Second',
        ]);
        await pumpEventQueue();

        // Switching windows while the second request waits must not rewrite
        // the window it was emitted from.
        notifier.updateSessionMuxWindowFocus(
          connectionId,
          sessionName: 'work',
          windowIndex: 5,
          windowId: '@4',
        );
        notificationService.releaseShow.complete();
        for (
          var attempt = 0;
          attempt < 20 &&
              notificationService.lastPayload?.notificationIdentifier !=
                  'second';
          attempt += 1
        ) {
          await pumpEventQueue();
        }
        final payload = notificationService.lastPayload!;
        expect(payload.notificationIdentifier, 'second');
        expect(payload.tmuxSessionName, 'work');
        expect(payload.tmuxWindowIndex, 3);
        expect(payload.tmuxWindowId, '@9');
      },
    );

    test(
      'terminal notification omits the mux window without published focus',
      () async {
        final notifier = container.read(activeSessionsProvider.notifier);
        final result = await notifier.connect(42, forceNew: true);
        final session = notifier.getSession(result.connectionId!)!;
        notificationService.releaseShow.complete();

        session.debugHandlePrivateOsc('99', const ['w=60000', 'Unfocused']);
        for (
          var attempt = 0;
          attempt < 20 && notificationService.lastPayload == null;
          attempt += 1
        ) {
          await pumpEventQueue();
        }
        final payload = notificationService.lastPayload!;
        expect(payload.tmuxSessionName, isNull);
        expect(payload.tmuxWindowIndex, isNull);
        expect(payload.tmuxWindowId, isNull);
      },
    );

    test('updateSessionMuxWindowFocus sanitizes routing identifiers', () async {
      final notifier = container.read(activeSessionsProvider.notifier);
      final result = await notifier.connect(42, forceNew: true);
      final connectionId = result.connectionId!;
      final session = notifier.getSession(connectionId)!;

      notifier.updateSessionMuxWindowFocus(
        connectionId,
        sessionName: 'work',
        windowIndex: 3,
        windowId: 'not-a-window-id',
      );
      expect(session.activeMuxWindowSessionName, 'work');
      expect(session.activeMuxWindowIndex, 3);
      expect(session.activeMuxWindowId, isNull);

      notifier.updateSessionMuxWindowFocus(
        connectionId,
        sessionName: '   ',
        windowIndex: 3,
        windowId: '@9',
      );
      expect(session.activeMuxWindowSessionName, isNull);
      expect(session.activeMuxWindowIndex, isNull);
      expect(session.activeMuxWindowId, isNull);

      notifier.updateSessionMuxWindowFocus(
        connectionId,
        sessionName: 'work',
        windowIndex: -1,
        windowId: '@9',
      );
      expect(session.activeMuxWindowSessionName, isNull);
      expect(session.activeMuxWindowIndex, isNull);
      expect(session.activeMuxWindowId, isNull);

      notifier.updateSessionMuxWindowFocus(
        connectionId,
        sessionName: null,
        windowIndex: null,
        windowId: null,
      );
      expect(session.activeMuxWindowSessionName, isNull);

      // Unknown connections are a no-op rather than a crash.
      notifier.updateSessionMuxWindowFocus(
        9999,
        sessionName: 'work',
        windowIndex: 3,
        windowId: '@9',
      );
    });

    test('cancelConnectionAttempt aborts an in-flight connect', () async {
      final cancellableService = _CancellableConnectSshService();
      final hostRepository = MockHostRepository();
      when(() => hostRepository.getById(any())).thenAnswer((_) async => null);
      final localContainer = ProviderContainer(
        overrides: [
          sshServiceProvider.overrideWithValue(cancellableService),
          hostRepositoryProvider.overrideWithValue(hostRepository),
          portForwardRepositoryProvider.overrideWithValue(
            _emptyPortForwardRepository(),
          ),
        ],
      );
      addTearDown(localContainer.dispose);
      final notifier = localContainer.read(activeSessionsProvider.notifier);

      final pending = notifier.connect(42, forceNew: true);
      await cancellableService.connectStarted.future;

      expect(notifier.cancelConnectionAttempt(42), isTrue);
      expect(notifier.getConnectionAttempt(42)?.cancelRequested, isTrue);
      expect(notifier.getConnectionAttempt(42)?.isCancelling, isTrue);

      final result = await pending;

      expect(result.cancelled, isTrue);
      expect(result.success, isFalse);
      expect(notifier.getConnectionAttempt(42)?.cancelled, isTrue);
      expect(notifier.getConnectionAttempt(42)?.isCancelling, isFalse);
      expect(cancellableService.receivedToken?.isCancelled, isTrue);
    });

    for (final alreadyCancelled in [false, true]) {
      test(
        'shows cancellation during host lookup, pre-cancelled=$alreadyCancelled',
        () async {
          final lookup = Completer<Host?>();
          final hosts = MockHostRepository();
          when(() => hosts.getById(42)).thenAnswer((_) => lookup.future);
          final service = _CancellableConnectSshService();
          final local = ProviderContainer(
            overrides: [
              sshServiceProvider.overrideWithValue(service),
              hostRepositoryProvider.overrideWithValue(hosts),
              portForwardRepositoryProvider.overrideWithValue(
                _emptyPortForwardRepository(),
              ),
            ],
          );
          addTearDown(local.dispose);
          final notifier = local.read(activeSessionsProvider.notifier);
          final token = SshConnectionCancellationToken();
          if (alreadyCancelled) token.cancel();
          final pending = notifier.connect(
            42,
            forceNew: true,
            cancellationToken: token,
          );
          if (!alreadyCancelled) token.cancel();
          await pumpEventQueue();
          final waiting = notifier.getConnectionAttempt(42);
          lookup.complete(null);
          final result = await pending;
          expect(waiting?.isCancelling, isTrue);
          expect(waiting?.latestMessage, 'Cancelling connection…');
          expect(result.cancelled, isTrue);
          expect(notifier.getConnectionAttempt(42)?.cancelled, isTrue);
          expect(service.receivedTokens, isEmpty);
        },
      );
    }

    test('a cancelled token shows as cancelling until it settles', () async {
      final sshService = _CancellableConnectSshService(
        settle: Completer<void>(),
      );
      final hostRepository = MockHostRepository();
      when(() => hostRepository.getById(any())).thenAnswer((_) async => null);
      final localContainer = ProviderContainer(
        overrides: [
          sshServiceProvider.overrideWithValue(sshService),
          hostRepositoryProvider.overrideWithValue(hostRepository),
          portForwardRepositoryProvider.overrideWithValue(
            _emptyPortForwardRepository(),
          ),
        ],
      );
      addTearDown(localContainer.dispose);
      final notifier = localContainer.read(activeSessionsProvider.notifier);
      final older = SshConnectionCancellationToken();
      final newer = SshConnectionCancellationToken();

      final pending = [
        notifier.connect(42, forceNew: true, cancellationToken: older),
        notifier.connect(42, forceNew: true, cancellationToken: newer),
      ];
      await pumpEventQueue();

      older.cancel();
      await pumpEventQueue();
      expect(notifier.getConnectionAttempt(42)?.isCancelling, isFalse);

      newer.cancel();
      await pumpEventQueue();
      expect(notifier.getConnectionAttempt(42)?.isCancelling, isTrue);

      sshService.settle!.complete();
      await Future.wait(pending);
      expect(notifier.getConnectionAttempt(42)?.isCancelling, isFalse);
      expect(notifier.getConnectionAttempt(42)?.cancelled, isTrue);
    });

    for (final demo in [false, true]) {
      test(
        '${demo ? 'skips' : 'counts'} ${demo ? 'demo' : 'real'} connections for the rating prompt',
        () async {
          final reviewPrompt = _RecordingAppReviewPromptService();
          final host = _automaticForwardHost(enabled: false).copyWith(
            label: demo ? 'App Review Demo · Rating' : 'Rating',
            tags: const Value('app-review,demo'),
          );
          final hostRepository = MockHostRepository();
          when(() => hostRepository.getById(host.id))
              .thenAnswer((_) async => host);
          when(() => hostRepository.updateLastConnected(host.id))
              .thenAnswer((_) async => true);
          final service = demo
              ? SshService(hostRepository: hostRepository)
              : fakeSshService;
          final localContainer = ProviderContainer(
            overrides: [
              sshServiceProvider.overrideWithValue(service),
              telemetryServiceProvider.overrideWithValue(telemetry),
              hostRepositoryProvider.overrideWithValue(hostRepository),
              portForwardRepositoryProvider.overrideWithValue(
                _emptyPortForwardRepository(),
              ),
              localNotificationServiceProvider.overrideWithValue(
                notificationService,
              ),
              terminalNotificationsNotifierProvider.overrideWith(
                _EnabledTerminalNotificationsNotifier.new,
              ),
              appReviewPromptServiceProvider.overrideWithValue(reviewPrompt),
            ],
          );
          addTearDown(localContainer.dispose);
          final notifier = localContainer.read(activeSessionsProvider.notifier);
          // Disconnect through the notifier and drain its follow-up work
          // before the container is disposed.
          addTearDown(() async {
            await notifier.disconnectAll();
            await pumpEventQueue();
          });

          final result = await notifier.connect(host.id, forceNew: true);
          await pumpEventQueue();

          expect(result.success, isTrue);
          expect(reviewPrompt.recordedConnections, demo ? 0 : 1);
        },
      );
    }

    test('silent recovery registers only matching projects on one transport and resumes by name', () async {
      final host = _automaticForwardHost(enabled: false).copyWith(
        projectDirectories: const Value(
          '[{"name":"app","directory":"/app"},{"name":"api","directory":"/api","themes":{"dark":"nord"}},{"name":"edited","directory":"/new"}]',
        ),
      );
      final hosts = MockHostRepository();
      when(() => hosts.getById(host.id)).thenAnswer((_) async => host);
      when(() => hosts.updateLastConnected(host.id))
          .thenAnswer((_) async => true);
      final service = _CapturingSshService(
        hostRepository: hosts,
        keyRepository: null,
      );
      final client = MockSshClient();
      when(client.close).thenAnswer((_) async {});
      when(() => client.isClosed).thenReturn(false);
      when(() => client.done).thenAnswer((_) => Completer<void>().future);
      service.result = SshConnectionResult(success: true, client: client);
      final local = ProviderContainer.test(
        overrides: [
          sshServiceProvider.overrideWithValue(service),
          telemetryServiceProvider.overrideWithValue(telemetry),
          hostRepositoryProvider.overrideWithValue(hosts),
          portForwardRepositoryProvider.overrideWithValue(
            _emptyPortForwardRepository(),
          ),
          localNotificationServiceProvider.overrideWithValue(
            notificationService,
          ),
          appReviewPromptServiceProvider.overrideWithValue(
            _RecordingAppReviewPromptService(),
          ),
        ],
      );
      final notifier = local.read(activeSessionsProvider.notifier);
      addTearDown(() async {
        await notifier.disconnectAll();
        await pumpEventQueue();
      });
      final connected = <String?>[];
      notifier.addLifecycleListener((event) {
        if (event is ActiveSessionConnectedEvent) {
          connected.add(event.projectIdentity);
        }
      });
      final previous = projectRestoreIdentity(
        const HostProject(name: 'edited', directory: '/old'),
        null,
      );
      SshConnectionCancellationToken restore(Set<String> ids) =>
          SshConnectionCancellationToken.forAutoRestore(
            expectedHostIdentity: computeOpenHostRestoreIdentity(host),
            restoreProjects: ids,
          );
      expect(
        (await notifier.connect(
          host.id,
          cancellationToken: restore({previous}),
        )).success,
        isFalse,
      );
      expect(service.capturedConfig, isNull);
      final ids = host.projects
          .take(2)
          .map((p) => projectRestoreIdentity(p, null))
          .toSet();
      final result = await notifier.connect(
        host.id,
        cancellationToken: restore({...ids, previous}),
      );
      expect(result.success, isTrue);
      expect(connected, unorderedEquals(ids));
      final sessions = service.getSessionsForHost(host.id);
      expect(sessions.map((s) => s.loginDirectory), ['/app', '/api']);
      expect(
        sessions.every((s) => s.isUnopenedRestore && s.client == client),
        isTrue,
      );
      expect(notifier.getConnectionsForHost(host.id), hasLength(2));
      expect(sessions.last.terminalThemeDarkId, 'nord');
      service.result = const SshConnectionResult(success: false);
      final resumed = await notifier.connect(
        host.id,
        cancellationToken: SshConnectionCancellationToken(projectName: 'api'),
      );
      expect(resumed.connectionId, sessions.last.connectionId);
      expect(resumed.reusedConnection, isTrue);
      await notifier.disconnect(sessions.first.connectionId);
      verifyNever(client.close);
      await notifier.disconnect(sessions.last.connectionId);
      verify(client.close).called(1);
    });

    test(
      'silent recovery adds the missing projects to the login of an open one',
      () async {
        final host = _automaticForwardHost(enabled: false).copyWith(
          projectDirectories: const Value(
            '[{"name":"app","directory":"/app"},{"name":"api","directory":"/api"}]',
          ),
        );
        final hosts = MockHostRepository();
        when(() => hosts.getById(host.id)).thenAnswer((_) async => host);
        when(() => hosts.updateLastConnected(host.id))
            .thenAnswer((_) async => true);
        final service = _CapturingSshService(
          hostRepository: hosts,
          keyRepository: null,
        );
        final client = MockSshClient();
        when(client.close).thenAnswer((_) async {});
        when(() => client.isClosed).thenReturn(false);
        when(() => client.done).thenAnswer((_) => Completer<void>().future);
        service.result = SshConnectionResult(success: true, client: client);
        final local = ProviderContainer.test(
          overrides: [
            sshServiceProvider.overrideWithValue(service),
            telemetryServiceProvider.overrideWithValue(telemetry),
            hostRepositoryProvider.overrideWithValue(hosts),
            portForwardRepositoryProvider.overrideWithValue(
              _emptyPortForwardRepository(),
            ),
            localNotificationServiceProvider.overrideWithValue(
              notificationService,
            ),
            appReviewPromptServiceProvider.overrideWithValue(
              _RecordingAppReviewPromptService(),
            ),
          ],
        );
        final notifier = local.read(activeSessionsProvider.notifier);
        addTearDown(() async {
          await notifier.disconnectAll();
          await pumpEventQueue();
        });
        final opened = await notifier.connect(
          host.id,
          forceNew: true,
          cancellationToken: SshConnectionCancellationToken(projectName: 'app'),
        );
        expect(opened.success, isTrue);
        // A second login would fail.
        service.result = const SshConnectionResult(success: false);

        Future<SshConnectionResult> restore() => notifier.connect(
          host.id,
          cancellationToken: SshConnectionCancellationToken.forAutoRestore(
            expectedHostIdentity: computeOpenHostRestoreIdentity(host),
            restoreProjects: {
              for (final project in host.projects)
                projectRestoreIdentity(project, null),
            },
          ),
        );
        final restored = await restore();
        expect(restored.success, isTrue);
        final sessions = service.getSessionsForHost(host.id);
        expect(sessions.map((s) => s.project!.name), ['app', 'api']);
        expect(sessions.every((s) => s.client == client), isTrue);
        expect(sessions.last.isUnopenedRestore, isTrue);

        // With every project open there is nothing left to add.
        final again = await restore();
        expect(again.reusedConnection, isTrue);
        expect(service.getSessionsForHost(host.id), hasLength(2));
      },
    );

    test(
      'silent recovery does not settle for a login to the old address',
      () async {
        var host = _automaticForwardHost(enabled: false);
        final hosts = MockHostRepository();
        when(() => hosts.getById(host.id)).thenAnswer((_) async => host);
        when(() => hosts.updateLastConnected(host.id))
            .thenAnswer((_) async => true);
        final service = _CapturingSshService(
          hostRepository: hosts,
          keyRepository: null,
        );
        SshConnectionResult login() {
          final client = MockSshClient();
          when(client.close).thenAnswer((_) async {});
          when(() => client.isClosed).thenReturn(false);
          when(() => client.done).thenAnswer((_) => Completer<void>().future);
          return SshConnectionResult(success: true, client: client);
        }

        service.result = login();
        final local = ProviderContainer.test(
          overrides: [
            sshServiceProvider.overrideWithValue(service),
            telemetryServiceProvider.overrideWithValue(telemetry),
            hostRepositoryProvider.overrideWithValue(hosts),
            portForwardRepositoryProvider.overrideWithValue(
              _emptyPortForwardRepository(),
            ),
            localNotificationServiceProvider.overrideWithValue(
              notificationService,
            ),
            appReviewPromptServiceProvider.overrideWithValue(
              _RecordingAppReviewPromptService(),
            ),
          ],
        );
        final notifier = local.read(activeSessionsProvider.notifier);
        addTearDown(() async {
          await notifier.disconnectAll();
          await pumpEventQueue();
        });
        final old = await notifier.connect(host.id);
        host = host.copyWith(hostname: 'new.example.com');
        service.result = login();
        final restored = await notifier.connect(
          host.id,
          cancellationToken: SshConnectionCancellationToken.forAutoRestore(
            expectedHostIdentity: computeOpenHostRestoreIdentity(host),
          ),
        );
        expect(restored.success, isTrue);
        expect(restored.reusedConnection, isFalse);
        expect(restored.connectionId, isNot(old.connectionId));
        expect(service.capturedConfig!.hostname, 'new.example.com');
      },
    );

    test('a cancelled share cannot overwrite the newer same-host connection progress', () async {
      final service = _CancellableConnectSshService(expectedAttempts: 2);
      final hosts = MockHostRepository();
      when(() => hosts.getById(any())).thenAnswer((_) async => null);
      final local = ProviderContainer(
        overrides: [
          sshServiceProvider.overrideWithValue(service),
          hostRepositoryProvider.overrideWithValue(hosts),
          portForwardRepositoryProvider.overrideWithValue(
            _emptyPortForwardRepository(),
          ),
        ],
      );
      addTearDown(local.dispose);
      final notifier = local.read(activeSessionsProvider.notifier);
      final token = SshConnectionCancellationToken();
      final first = notifier.connect(
        42,
        cancellationToken: token,
        forceNew: true,
      );
      await service.connectStarted.future;
      final firstOwner = notifier.connectionProgressOwner(42);
      final second = notifier.connect(42, forceNew: true);
      await service.allAttemptsStarted.future;
      final secondOwner = notifier.connectionProgressOwner(42);
      expect(secondOwner, isNot(same(firstOwner)));
      final progress = notifier.getConnectionAttempt(42);
      token.cancel();
      expect((await first).cancelled, isTrue);
      expect(notifier.connectionProgressOwner(42), same(secondOwner));
      expect(notifier.getConnectionAttempt(42), same(progress));
      expect(progress?.isInProgress, isTrue);
      expect(service.receivedTokens.last.isCancelled, isFalse);
      expect(notifier.cancelConnectionAttempt(42), isTrue);
      expect((await second).cancelled, isTrue);
    });

    test('cancelConnectionAttempt is a no-op without an attempt', () async {
      final notifier = container.read(activeSessionsProvider.notifier);

      expect(notifier.cancelConnectionAttempt(99), isFalse);
      expect(notifier.getConnectionAttempt(99), isNull);
    });

    test(
      'cancelConnectionAttempt aborts every concurrent same-host attempt',
      () async {
        final cancellableService = _CancellableConnectSshService(
          expectedAttempts: 2,
        );
        final hostRepository = MockHostRepository();
        when(() => hostRepository.getById(any())).thenAnswer((_) async => null);
        final localContainer = ProviderContainer(
          overrides: [
            sshServiceProvider.overrideWithValue(cancellableService),
            hostRepositoryProvider.overrideWithValue(hostRepository),
            portForwardRepositoryProvider.overrideWithValue(
              _emptyPortForwardRepository(),
            ),
          ],
        );
        addTearDown(localContainer.dispose);
        final notifier = localContainer.read(activeSessionsProvider.notifier);

        final first = notifier.connect(42, forceNew: true);
        final second = notifier.connect(42, forceNew: true);
        await cancellableService.allAttemptsStarted.future;

        expect(cancellableService.receivedTokens, hasLength(2));
        expect(notifier.cancelConnectionAttempt(42), isTrue);

        final results = await Future.wait([first, second]);

        expect(results.every((result) => result.cancelled), isTrue);
        expect(
          cancellableService.receivedTokens.every((token) => token.isCancelled),
          isTrue,
          reason: 'both concurrent attempts must observe cancellation',
        );
      },
    );

    test('honors cancellation that races a reused connection', () async {
      final localSshService = _FakeActiveSessionsSshService();
      final hostRepository = MockHostRepository();
      when(() => hostRepository.getById(any())).thenAnswer((_) async => null);
      final localContainer = ProviderContainer(
        overrides: [
          sshServiceProvider.overrideWithValue(localSshService),
          hostRepositoryProvider.overrideWithValue(hostRepository),
          portForwardRepositoryProvider.overrideWithValue(
            _emptyPortForwardRepository(),
          ),
        ],
      );
      addTearDown(localContainer.dispose);
      final notifier = localContainer.read(activeSessionsProvider.notifier);

      final established = await notifier.connect(42, forceNew: true);
      expect(established.success, isTrue);

      // A reusing attempt cancelled before it settles must not hand back the
      // live session, but must also leave that shared session connected.
      final reusing = notifier.connect(42);
      notifier.cancelConnectionAttempt(42);
      final result = await reusing;

      expect(result.cancelled, isTrue);
      expect(result.connectionId, isNull);
      expect(
        localSshService.getSession(established.connectionId!),
        isNotNull,
        reason: 'a reused session belongs to the earlier caller',
      );
    });

    for (final revoke in [true, false]) {
      test(
        'a share only holds forwarding on its own new connection (revoked=$revoke)',
        () async {
          final gate = Completer<void>();
          final service = _FakeActiveSessionsSshService(connectGate: gate);
          final hosts = MockHostRepository();
          when(() => hosts.getById(42))
              .thenAnswer((_) async => _automaticForwardHost(enabled: true));
          final local = ProviderContainer(
            overrides: [
              sshServiceProvider.overrideWithValue(service),
              hostRepositoryProvider.overrideWithValue(hosts),
              portForwardRepositoryProvider.overrideWithValue(
                _emptyPortForwardRepository(),
              ),
            ],
          );
          addTearDown(local.dispose);
          final notifier = local.read(activeSessionsProvider.notifier);
          final normal = notifier.connect(42, forceNew: true);
          await service.connectStarted.future;
          final token = SshConnectionCancellationToken(
            deferAutomaticForwarding: true,
          );
          final shared = notifier.connect(
            42,
            forceNew: true,
            cancellationToken: token,
          );
          await pumpEventQueue();
          expect(notifier.isAutomaticForwardingHeld(42), isFalse);
          if (revoke) token.cancel();
          gate.complete();
          final other = await normal;
          final result = await shared;
          expect(result.cancelled, revoke);
          await notifier.reconfigureAutomaticPortForwardingForHost(42);
          final ordinary =
              service.getSession(other.connectionId!)!
                  as _RecordingAutomaticForwardSession;
          expect(ordinary.automaticConfigurations.last.enabled, isTrue);
          expect(notifier.isAutomaticForwardingHeld(42), isFalse);
          if (!revoke) {
            final owned =
                service.getSession(result.connectionId!)!
                    as _RecordingAutomaticForwardSession;
            expect(owned.automaticConfigurations.last.enabled, isFalse);
            await notifier.disconnect(other.connectionId!);
            expect(
              notifier.isForwardingHeldForConnection(42, owned.connectionId),
              isTrue,
            );
            await notifier.startForwardingForConnection(42, owned.connectionId);
            expect(owned.automaticConfigurations.last.enabled, isTrue);
          }
          await notifier.disconnectAll();
        },
      );
    }

    test(
      'a link and share keep independent forwarding decisions on one host',
      () async {
        final notifier = container.read(activeSessionsProvider.notifier);
        final both = await Future.wait([
          notifier.connect(
            42,
            forceNew: true,
            cancellationToken: SshConnectionCancellationToken.forLink(),
          ),
          notifier.connect(
            42,
            forceNew: true,
            cancellationToken: SshConnectionCancellationToken(
              deferAutomaticForwarding: true,
            ),
          ),
        ]);
        final link = both.first.connectionId!;
        final share = both.last.connectionId!;
        expect(notifier.isForwardingHeldForConnection(42, link), isTrue);
        expect(notifier.isShareForwardingHeld(link), isFalse);
        expect(notifier.isShareForwardingHeld(share), isTrue);
        for (var tap = 0; tap < 2; tap++) {
          await notifier.startForwardingForConnection(42, share);
          expect(notifier.isForwardingHeldForConnection(42, share), isFalse);
          expect(notifier.isForwardingHeldForConnection(42, link), isTrue);
        }
        await notifier.startForwardingForConnection(42, link);
        expect(notifier.isForwardingHeldForConnection(42, link), isFalse);
      },
    );

    test('Start on a share releases only the displayed connection', () async {
      final notifier = container.read(activeSessionsProvider.notifier);
      Future<int> shared() async => (await notifier.connect(
        42,
        forceNew: true,
        cancellationToken: SshConnectionCancellationToken(
          deferAutomaticForwarding: true,
        ),
      )).connectionId!;
      final first = await shared();
      final other = await shared();
      expect(notifier.isForwardingHeldForConnection(42, first), isTrue);
      expect(notifier.isForwardingHeldForConnection(42, other), isTrue);
      await notifier.releaseAutomaticForwardingHold(42);
      expect(notifier.isForwardingHeldForConnection(42, other), isTrue);
      await notifier.startForwardingForConnection(42, first);
      expect(notifier.isForwardingHeldForConnection(42, first), isFalse);
      expect(notifier.isForwardingHeldForConnection(42, other), isTrue);
      await notifier.disconnect(first);
      await notifier.startForwardingForConnection(42, first);
      expect(notifier.isForwardingHeldForConnection(42, other), isTrue);
      await notifier.startForwardingForConnection(42, other);
      expect(notifier.isForwardingHeldForConnection(42, other), isFalse);
    });

    test('a link hold keeps automatic forwarding off until released', () async {
      final session = _RecordingAutomaticForwardSession(
        connectionId: 1,
        hostId: 42,
        client: MockSshClient(),
        config: const SshConnectionConfig(
          hostname: 'dev.example.com',
          port: 22,
          username: 'tester',
        ),
        name: 'link',
        configurationLog: <String>[],
      );
      final hostRepository = MockHostRepository();
      when(() => hostRepository.getById(42))
          .thenAnswer((_) async => _automaticForwardHost(enabled: true));
      final sessions = <SshSession>[];
      final connectionStates = <int, SshConnectionState>{};
      final localContainer = ProviderContainer(
        overrides: [
          hostRepositoryProvider.overrideWithValue(hostRepository),
          portForwardRepositoryProvider.overrideWithValue(
            _emptyPortForwardRepository(),
          ),
          activeSessionsProvider.overrideWith(
            () => _OwnershipActiveSessionsNotifier(
              sessions: sessions,
              connectionStates: connectionStates,
            ),
          ),
        ],
      );
      addTearDown(localContainer.dispose);
      final notifier = localContainer.read(activeSessionsProvider.notifier)
        // A link is about to open the host's first connection.
        ..holdAutomaticForwardingUntilStarted(42);
      sessions.add(session);
      connectionStates[session.connectionId] = SshConnectionState.connected;

      await notifier.reconfigureAutomaticPortForwardingForHost(42);

      expect(notifier.isAutomaticForwardingHeld(42), isTrue);
      expect(session.automaticConfigurations.last.enabled, isFalse);

      await notifier.releaseAutomaticForwardingHold(42);

      expect(notifier.isAutomaticForwardingHeld(42), isFalse);
      expect(session.automaticConfigurations.last.enabled, isTrue);
    });

    test('a link never holds a host that already has a connection', () async {
      final session = _RecordingAutomaticForwardSession(
        connectionId: 1,
        hostId: 42,
        client: MockSshClient(),
        config: const SshConnectionConfig(
          hostname: 'dev.example.com',
          port: 22,
          username: 'tester',
        ),
        name: 'existing',
        configurationLog: <String>[],
      );
      final localContainer = ProviderContainer(
        overrides: [
          activeSessionsProvider.overrideWith(
            () => _OwnershipActiveSessionsNotifier(
              sessions: [session],
              connectionStates: {
                session.connectionId: SshConnectionState.connected,
              },
            ),
          ),
        ],
      );
      addTearDown(localContainer.dispose);
      final notifier = localContainer.read(activeSessionsProvider.notifier)
        ..holdAutomaticForwardingUntilStarted(42);

      expect(notifier.isAutomaticForwardingHeld(42), isFalse);
    });

    test('keeps ownership on a connected sibling during reconnect', () async {
      final configurationLog = <String>[];
      final older = _RecordingAutomaticForwardSession(
        connectionId: 1,
        hostId: 42,
        client: MockSshClient(),
        config: const SshConnectionConfig(
          hostname: 'dev.example.com',
          port: 22,
          username: 'tester',
        ),
        name: 'older',
        configurationLog: configurationLog,
      );
      final newer = _RecordingAutomaticForwardSession(
        connectionId: 2,
        hostId: 42,
        client: MockSshClient(),
        config: const SshConnectionConfig(
          hostname: 'dev.example.com',
          port: 22,
          username: 'tester',
        ),
        name: 'newer',
        configurationLog: configurationLog,
      );
      await older.updateAutomaticPortForwardProcessRoots({7300});
      final hostRepository = MockHostRepository();
      when(() => hostRepository.getById(42))
          .thenAnswer((_) async => _automaticForwardHost(enabled: true));
      final localContainer = ProviderContainer(
        overrides: [
          hostRepositoryProvider.overrideWithValue(hostRepository),
          portForwardRepositoryProvider.overrideWithValue(
            _emptyPortForwardRepository(),
          ),
          activeSessionsProvider.overrideWith(
            () => _OwnershipActiveSessionsNotifier(
              sessions: [older, newer],
              connectionStates: {
                older.connectionId: SshConnectionState.connected,
                newer.connectionId: SshConnectionState.reconnecting,
              },
            ),
          ),
        ],
      );
      addTearDown(localContainer.dispose);

      await localContainer
          .read(activeSessionsProvider.notifier)
          .reconfigureAutomaticPortForwardingForHost(42);

      expect(configurationLog, ['newer:false', 'older:true']);
      expect(older.automaticConfigurations.last.enabled, isTrue);
      expect(newer.automaticConfigurations.last.enabled, isFalse);
    });

    test('disables the old owner before enabling a newer sibling', () async {
      final configurationLog = <String>[];
      final older = _RecordingAutomaticForwardSession(
        connectionId: 1,
        hostId: 42,
        client: MockSshClient(),
        config: const SshConnectionConfig(
          hostname: 'dev.example.com',
          port: 22,
          username: 'tester',
        ),
        name: 'older',
        configurationLog: configurationLog,
      );
      final newer = _RecordingAutomaticForwardSession(
        connectionId: 2,
        hostId: 42,
        client: MockSshClient(),
        config: const SshConnectionConfig(
          hostname: 'dev.example.com',
          port: 22,
          username: 'tester',
        ),
        name: 'newer',
        configurationLog: configurationLog,
      );
      await older.updateAutomaticPortForwardProcessRoots({7300});
      final hostRepository = MockHostRepository();
      when(() => hostRepository.getById(42))
          .thenAnswer((_) async => _automaticForwardHost(enabled: true));
      final localContainer = ProviderContainer(
        overrides: [
          hostRepositoryProvider.overrideWithValue(hostRepository),
          portForwardRepositoryProvider.overrideWithValue(
            _emptyPortForwardRepository(),
          ),
          activeSessionsProvider.overrideWith(
            () => _OwnershipActiveSessionsNotifier(
              sessions: [older, newer],
              connectionStates: {
                older.connectionId: SshConnectionState.connected,
                newer.connectionId: SshConnectionState.connected,
              },
            ),
          ),
        ],
      );
      addTearDown(localContainer.dispose);

      await localContainer
          .read(activeSessionsProvider.notifier)
          .reconfigureAutomaticPortForwardingForHost(42);

      expect(configurationLog, ['older:false', 'newer:true']);
      expect(newer.automaticPortForwardProcessRoots, contains(7300));
    });

    test('assigns shared host services to one duplicate saved host', () async {
      final primary = _RecordingAutomaticForwardSession(
        connectionId: 1,
        hostId: 42,
        client: MockSshClient(),
        config: const SshConnectionConfig(
          hostname: 'dev.example.com',
          port: 22,
          username: 'tester',
        ),
      );
      final secondary = _RecordingAutomaticForwardSession(
        connectionId: 2,
        hostId: 43,
        client: MockSshClient(),
        config: const SshConnectionConfig(
          hostname: 'dev.example.com',
          port: 22,
          username: 'tester',
        ),
        useRecordedTunnels: true,
      );
      secondary.tunnels[-1] = const ActiveTunnelInfo(
        portForwardId: -1,
        localHost: '127.0.0.1',
        localPort: 49152,
        browserHost: 'secondary.localhost',
        browserPort: 49152,
        remoteHost: '127.0.0.1',
        remotePort: 3000,
        isLocal: true,
        isAutomatic: true,
        isShellRelated: true,
      );
      final hostRepository = MockHostRepository();
      when(() => hostRepository.getById(42))
          .thenAnswer((_) async => _automaticForwardHost(enabled: true));
      when(
        () => hostRepository.getById(43),
      ).thenAnswer((_) async => _automaticForwardHost(enabled: true, id: 43));
      when(
        () => hostRepository.resolveProxyName(
          hostId: any(named: 'hostId'),
          label: any(named: 'label'),
          customName: any(named: 'customName'),
        ),
      ).thenAnswer((invocation) async {
        final hostId = invocation.namedArguments[#hostId]! as int;
        return 'dev-box-$hostId';
      });
      final localContainer = ProviderContainer(
        overrides: [
          hostRepositoryProvider.overrideWithValue(hostRepository),
          portForwardRepositoryProvider.overrideWithValue(
            _emptyPortForwardRepository(),
          ),
          activeSessionsProvider.overrideWith(
            () => _OwnershipActiveSessionsNotifier(
              sessions: [primary, secondary],
              connectionStates: {
                primary.connectionId: SshConnectionState.connected,
                secondary.connectionId: SshConnectionState.connected,
              },
            ),
          ),
        ],
      );
      addTearDown(localContainer.dispose);

      await localContainer
          .read(activeSessionsProvider.notifier)
          .reconfigureAutomaticPortForwardingForHost(43);

      expect(
        primary.automaticConfigurations.last.includeHostLevelListeners,
        isTrue,
      );
      expect(
        primary.automaticConfigurations.last.excludedRemoteListeners,
        contains(remoteTcpListenerKey('127.0.0.1', 3000)),
      );
      expect(
        secondary.automaticConfigurations.last.includeHostLevelListeners,
        isFalse,
      );
      expect(
        primary.automaticConfigurations.last.proxyHost,
        'dev-box-42.localhost',
      );
      expect(
        secondary.automaticConfigurations.last.proxyHost,
        'dev-box-43.localhost',
      );
      expect(primary.shellLineageToken, isNot(secondary.shellLineageToken));
    });

    for (final (
          name,
          hostname,
          otherHostname,
          username,
          otherUsername,
          jumpHostname,
          otherJumpHostname,
        )
        in const [
          (
            'does not exclude shell ports from a different SSH endpoint',
            'dev.example.com',
            'other.example.com',
            'tester',
            'tester',
            null,
            null,
          ),
          (
            'keeps case-sensitive usernames on separate automatic endpoints',
            'dev.example.com',
            'dev.example.com',
            'Build',
            'build',
            null,
            null,
          ),
          (
            'keeps distinct jump routes on separate automatic endpoints',
            'internal.example.com',
            'internal.example.com',
            'tester',
            'tester',
            'east-bastion.example.com',
            'west-bastion.example.com',
          ),
        ]) {
      test(name, () async {
        final primary = _RecordingAutomaticForwardSession(
          connectionId: 1,
          hostId: 42,
          client: MockSshClient(),
          config: SshConnectionConfig(
            hostname: hostname,
            port: 22,
            username: username,
            jumpHost: jumpHostname == null
                ? null
                : SshConnectionConfig(
                    hostname: jumpHostname,
                    port: 22,
                    username: 'jump',
                  ),
          ),
        );
        final unrelated = _RecordingAutomaticForwardSession(
          connectionId: 2,
          hostId: 43,
          client: MockSshClient(),
          config: SshConnectionConfig(
            hostname: otherHostname,
            port: 22,
            username: otherUsername,
            jumpHost: otherJumpHostname == null
                ? null
                : SshConnectionConfig(
                    hostname: otherJumpHostname,
                    port: 22,
                    username: 'jump',
                  ),
          ),
          useRecordedTunnels: true,
        );
        unrelated.tunnels[-1] = const ActiveTunnelInfo(
          portForwardId: -1,
          localHost: '127.0.0.1',
          localPort: 49152,
          browserHost: 'other.localhost',
          browserPort: 49152,
          remoteHost: '127.0.0.1',
          remotePort: 3000,
          isLocal: true,
          isAutomatic: true,
          isShellRelated: true,
        );
        final hostRepository = MockHostRepository();
        when(() => hostRepository.getById(42))
            .thenAnswer((_) async => _automaticForwardHost(enabled: true));
        final localContainer = ProviderContainer(
          overrides: [
            hostRepositoryProvider.overrideWithValue(hostRepository),
            portForwardRepositoryProvider.overrideWithValue(
              _emptyPortForwardRepository(),
            ),
            activeSessionsProvider.overrideWith(
              () => _OwnershipActiveSessionsNotifier(
                sessions: [primary, unrelated],
                connectionStates: {
                  primary.connectionId: SshConnectionState.connected,
                  unrelated.connectionId: SshConnectionState.connected,
                },
              ),
            ),
          ],
        );
        addTearDown(localContainer.dispose);

        await localContainer
            .read(activeSessionsProvider.notifier)
            .reconfigureAutomaticPortForwardingForHost(42);

        expect(
          primary.automaticConfigurations.last.excludedRemoteListeners,
          isNot(contains(remoteTcpListenerKey('127.0.0.1', 3000))),
        );
      });
    }

    test('manual exclusions stay stable on automatic events and track reverse listeners', () async {
      final changes = StreamController<void>.broadcast(sync: true);
      addTearDown(changes.close);
      final service = _FakeActiveSessionsSshService(
        useRecordedTunnels: true,
        tunnelChanges: changes,
      );
      final hosts = MockHostRepository();
      when(() => hosts.getById(42))
          .thenAnswer((_) async => _automaticForwardHost(enabled: true));
      final localContainer = ProviderContainer(
        overrides: [
          sshServiceProvider.overrideWithValue(service),
          hostRepositoryProvider.overrideWithValue(hosts),
          portForwardRepositoryProvider.overrideWithValue(
            _emptyPortForwardRepository(),
          ),
        ],
      );
      addTearDown(localContainer.dispose);
      final notifier = localContainer.read(activeSessionsProvider.notifier);
      final result = await notifier.connect(42, forceNew: true);
      expect(result.success, isTrue);
      final session =
          service.getSession(result.connectionId!)!
              as _RecordingAutomaticForwardSession;
      var configured = session.automaticConfigurations.length;
      for (final (id, port, remoteHost, isLocal, automatic) in [
        (1, 3000, 'localhost', true, false),
        (-1, 3001, '127.0.0.1', true, true),
        (2, 3002, 'localhost', false, false),
      ]) {
        session.tunnels[id] = ActiveTunnelInfo(
          portForwardId: id,
          localHost: '127.0.0.1',
          localPort: port + 1000,
          remoteHost: remoteHost,
          remotePort: port,
          isLocal: isLocal,
          isAutomatic: automatic,
        );
        changes.add(null);
        await pumpEventQueue();
        if (automatic) {
          expect(session.automaticConfigurations, hasLength(configured));
        } else {
          expect(session.automaticConfigurations.last.excludedRemoteListeners, {
            ...remoteTcpListenerExclusionKeys('localhost', 3000),
            if (!isLocal) ...remoteTcpListenerExclusionKeys('localhost', 3002),
          });
          configured = session.automaticConfigurations.length;
        }
      }
      session.tunnels.remove(2);
      changes.add(null);
      await pumpEventQueue();
      expect(
        session.automaticConfigurations.last.excludedRemoteListeners,
        remoteTcpListenerExclusionKeys('localhost', 3000),
      );
    });

    test(
      'single-host endpoint skips discovery for shell-owned forwards',
      () async {
        final changes = StreamController<void>.broadcast(sync: true);
        addTearDown(changes.close);
        final service = _FakeActiveSessionsSshService(
          useRecordedTunnels: true,
          tunnelChanges: changes,
        );
        final hosts = MockHostRepository();
        when(() => hosts.getById(42))
            .thenAnswer((_) async => _automaticForwardHost(enabled: true));
        final localContainer = ProviderContainer(
          overrides: [
            sshServiceProvider.overrideWithValue(service),
            hostRepositoryProvider.overrideWithValue(hosts),
            portForwardRepositoryProvider.overrideWithValue(
              _emptyPortForwardRepository(),
            ),
          ],
        );
        addTearDown(localContainer.dispose);
        final notifier = localContainer.read(activeSessionsProvider.notifier);
        final result = await notifier.connect(42, forceNew: true);
        await pumpEventQueue();
        final session =
            service.getSession(result.connectionId!)!
                as _RecordingAutomaticForwardSession;
        final configured = session.automaticConfigurations.length;
        expect(configured, greaterThan(0));

        session.tunnels[-1] = const ActiveTunnelInfo(
          portForwardId: -1,
          localHost: '127.0.0.1',
          localPort: 4000,
          remoteHost: '127.0.0.1',
          remotePort: 3000,
          isLocal: true,
          isAutomatic: true,
          isShellRelated: true,
        );
        changes.add(null);
        await pumpEventQueue();

        expect(session.automaticConfigurations, hasLength(configured));
      },
    );

    test('excludes stopped saved local forwards from discovery', () async {
      final primary = _RecordingAutomaticForwardSession(
        connectionId: 1,
        hostId: 42,
        client: MockSshClient(),
        config: const SshConnectionConfig(
          hostname: 'dev.example.com',
          port: 22,
          username: 'tester',
        ),
      );
      final hostRepository = MockHostRepository();
      when(() => hostRepository.getById(42))
          .thenAnswer((_) async => _automaticForwardHost(enabled: true));
      final portForwardRepository = _MockPortForwardRepository();
      when(() => portForwardRepository.getByHostId(42)).thenAnswer(
        (_) async => [
          PortForward(
            id: 1,
            name: 'Saved web',
            hostId: 42,
            forwardType: 'local',
            localHost: '127.0.0.1',
            localPort: 8080,
            remoteHost: 'localhost',
            remotePort: 3000,
            autoStart: false,
            createdAt: DateTime(2026),
          ),
        ],
      );
      final localContainer = ProviderContainer(
        overrides: [
          hostRepositoryProvider.overrideWithValue(hostRepository),
          portForwardRepositoryProvider.overrideWithValue(
            portForwardRepository,
          ),
          activeSessionsProvider.overrideWith(
            () => _OwnershipActiveSessionsNotifier(
              sessions: [primary],
              connectionStates: {
                primary.connectionId: SshConnectionState.connected,
              },
            ),
          ),
        ],
      );
      addTearDown(localContainer.dispose);

      await localContainer
          .read(activeSessionsProvider.notifier)
          .reconfigureAutomaticPortForwardingForHost(42);

      expect(
        primary.automaticConfigurations.last.excludedRemoteListeners,
        contains(remoteTcpListenerKey('localhost', 3000)),
      );
      expect(
        primary.automaticConfigurations.last.excludedRemoteListeners,
        contains(remoteTcpListenerKey('::1', 3000)),
      );
    });

    test(
      'reloads automatic forwarding settings after a slow connect',
      () async {
        final connectGate = Completer<void>();
        final slowSshService = _FakeActiveSessionsSshService(
          connectGate: connectGate,
        );
        final hostRepository = MockHostRepository();
        var currentHost = _automaticForwardHost(enabled: true);
        when(() => hostRepository.getById(42))
            .thenAnswer((_) async => currentHost);
        final localContainer = ProviderContainer(
          overrides: [
            sshServiceProvider.overrideWithValue(slowSshService),
            hostRepositoryProvider.overrideWithValue(hostRepository),
            portForwardRepositoryProvider.overrideWithValue(
              _emptyPortForwardRepository(),
            ),
          ],
        );
        addTearDown(localContainer.dispose);
        final notifier = localContainer.read(activeSessionsProvider.notifier);

        final connection = notifier.connect(42, forceNew: true);
        await slowSshService.connectStarted.future;
        currentHost = _automaticForwardHost(enabled: false);
        connectGate.complete();
        final result = await connection;
        await pumpEventQueue();

        final session =
            slowSshService.getSession(result.connectionId!)!
                as _RecordingAutomaticForwardSession;
        expect(session.automaticConfigurations, isNotEmpty);
        expect(session.automaticConfigurations.last.enabled, isFalse);
      },
    );

    test('serializes automatic forwarding reconfiguration per host', () async {
      final localSshService = _FakeActiveSessionsSshService();
      final hostRepository = MockHostRepository();
      when(() => hostRepository.getById(42))
          .thenAnswer((_) async => _automaticForwardHost(enabled: false));
      when(
        () => hostRepository.resolveProxyName(
          hostId: any(named: 'hostId'),
          label: any(named: 'label'),
          customName: any(named: 'customName'),
        ),
      ).thenAnswer((invocation) async {
        final customName = invocation.namedArguments[#customName] as String?;
        return customName ?? 'dev-box-42';
      });
      final localContainer = ProviderContainer(
        overrides: [
          sshServiceProvider.overrideWithValue(localSshService),
          hostRepositoryProvider.overrideWithValue(hostRepository),
          portForwardRepositoryProvider.overrideWithValue(
            _emptyPortForwardRepository(),
          ),
        ],
      );
      addTearDown(localContainer.dispose);
      final notifier = localContainer.read(activeSessionsProvider.notifier);
      final result = await notifier.connect(42, forceNew: true);
      await pumpEventQueue();
      final session =
          localSshService.getSession(result.connectionId!)!
              as _RecordingAutomaticForwardSession;
      session.automaticConfigurations.clear();

      final firstLoad = Completer<Host?>();
      final secondLoad = Completer<Host?>();
      var loadCount = 0;
      when(() => hostRepository.getById(42)).thenAnswer((_) {
        loadCount++;
        return loadCount <= 2 ? firstLoad.future : secondLoad.future;
      });

      final first = notifier.reconfigureAutomaticPortForwardingForHost(42);
      final second = notifier.reconfigureAutomaticPortForwardingForHost(42);
      await pumpEventQueue();
      expect(loadCount, 1);

      firstLoad.complete(_automaticForwardHost(enabled: false));
      await pumpEventQueue(times: 10);
      expect(loadCount, 3);
      secondLoad.complete(
        _automaticForwardHost(enabled: true, portProxyName: 'api'),
      );
      await Future.wait([first, second]);

      expect(session.automaticConfigurations.map((config) => config.enabled), [
        false,
        true,
      ]);
      expect(session.automaticConfigurations.last.proxyHost, 'api.localhost');
    });

    test('syncBackgroundStatus publishes counts for active sessions', () async {
      final notifier = container.read(activeSessionsProvider.notifier);

      final result = await notifier.connect(42, forceNew: true);
      expect(result.success, isTrue);

      await Future<void>.delayed(Duration.zero);
      methodCalls.clear();
      await notifier.syncBackgroundStatus();

      expect(methodCalls, hasLength(1));
      expect(methodCalls.single.method, 'updateStatus');
      final arguments = Map<String, Object?>.from(
        methodCalls.single.arguments as Map<Object?, Object?>,
      );
      expect(arguments, <String, Object?>{
        'connectionCount': 1,
        'connectedCount': 1,
      });
    });

    test(
      'publishes active connection metadata when terminal theme changes',
      () async {
        final notifier = container.read(activeSessionsProvider.notifier);
        final result = await notifier.connect(42, forceNew: true);
        expect(result.success, isTrue);
        final connectionId = result.connectionId!;
        final previewUpdates = <int>[];
        var activeSessionEmissions = 0;
        final activeSub = container.listen<Map<int, SshConnectionState>>(
          activeSessionsProvider,
          (_, _) => activeSessionEmissions++,
        );
        addTearDown(activeSub.close);
        final themePublished = Completer<void>();
        final subscription = container.listen<int>(
          connectionPreviewRevisionForProvider(connectionId),
          (_, next) {
            previewUpdates.add(next);
            if (!themePublished.isCompleted) {
              themePublished.complete();
            }
          },
        );
        addTearDown(subscription.close);

        fakeSshService.getSession(connectionId)!.terminalTheme =
            monkey_themes.TerminalThemes.defaultDarkTheme;
        await themePublished.future;

        expect(previewUpdates, isNotEmpty);
        expect(activeSessionEmissions, 0);
        expect(
          notifier.getActiveConnections().single.terminalTheme,
          monkey_themes.TerminalThemes.defaultDarkTheme,
        );
      },
    );

    test('previews follow a terminal only while they are on screen', () async {
      final notifier = container.read(activeSessionsProvider.notifier);
      final result = await notifier.connect(42, forceNew: true);
      final connectionId = result.connectionId!;
      final session = fakeSshService.getSession(connectionId)!;
      final shell = MockSessionWithChannel();
      final stdout = StreamController<Uint8List>();
      addTearDown(stdout.close);
      when(() => shell.stdout).thenAnswer((_) => stdout.stream);
      when(() => shell.stderr).thenAnswer((_) => const Stream.empty());
      when(() => shell.done).thenAnswer((_) => Completer<void>().future);
      when(() => session.client.execute(any(), pty: any(named: 'pty')))
          .thenAnswer((_) async => shell);
      await session.getShell();
      addTearDown(() => session.closeShell(waitForStreams: false));
      String? preview() =>
          notifier.getActiveConnection(connectionId)!.preview?.trim();
      Future<void> receive(String text) async {
        stdout.add(utf8.encode('\r$text'));
        await _waitUntil(
          () =>
              session.terminal!.buffer.lines[0].getText(0, 80).startsWith(text),
        );
      }

      var activeSessionUpdates = 0;
      var previewRevisionUpdates = 0;
      final subscription = container.listen(
        activeSessionsProvider,
        (_, _) => activeSessionUpdates++,
      );
      final previewSubscription = container.listen(
        connectionPreviewRevisionForProvider(connectionId),
        (_, _) => previewRevisionUpdates++,
      );
      addTearDown(subscription.close);
      addTearDown(previewSubscription.close);
      await receive('unseen');
      // Longer than the one interval a preview may be held back.
      await Future<void>.delayed(
        terminalPreviewInterval + const Duration(milliseconds: 50),
      );
      expect(preview(), isNull);
      expect(activeSessionUpdates, 0);
      expect(previewRevisionUpdates, 0);

      // Coming on screen it is current at once, and then follows without
      // replacing activeSessionsProvider.state.
      final viewers = container.read(previewedConnectionsProvider);
      final removeFirst = viewers.add(connectionId);
      final removeSecond = viewers.add(connectionId);
      expect(preview(), 'unseen');
      await pumpEventQueue();
      expect(activeSessionUpdates, 0);
      expect(previewRevisionUpdates, 1);
      await receive('watched');
      await _waitUntil(() => preview() == 'watched');
      expect(activeSessionUpdates, 0);

      removeFirst();
      await receive('visible');
      await _waitUntil(() => preview() == 'visible');
      expect(activeSessionUpdates, 0);
      removeSecond();
      expect(session.previewed.value, isFalse);
    });

    test('a chat preview is built only when somebody looks', () async {
      final notifier = container.read(activeSessionsProvider.notifier);
      final result = await notifier.connect(42, forceNew: true);
      final connectionId = result.connectionId!;
      final session = fakeSshService.getSession(connectionId)!;
      var built = 0;
      bool defer(String text) =>
          notifier.deferSessionNativeAcpPreview(connectionId, () {
            built++;
            return (
              text: text,
              snapshot: AcpNativePreviewSnapshot(lines: const []),
            );
          });

      expect(defer('no chat'), isFalse);
      notifier.updateSessionNativeAcpFocus(
        connectionId,
        key: AcpSessionKey.of(
          hostId: 42,
          providerId: 'pi',
          bridgeId: 'bridge-1',
          acpSessionId: 'session-1',
        ),
      );
      for (var i = 0; i < 20; i++) {
        expect(defer('chunk $i'), isTrue);
      }
      expect(built, 0);
      expect(notifier.getActiveConnection(connectionId)!.preview, 'chunk 19');
      expect(session.activeNativeAcpPreviewSnapshot, isNotNull);
      expect(built, 1);

      // A card on screen needs every update now.
      final remove = container
          .read(previewedConnectionsProvider)
          .add(connectionId);
      expect(defer('live'), isFalse);
      notifier.updateSessionNativeAcpPreview(connectionId, 'live');
      expect(session.activeNativeAcpPreview, 'live');
      remove();
      expect(defer('later'), isTrue);
      expect(session.activeNativeAcpPreview, 'later');
    });

    test('persists native focus in active connection metadata', () async {
      final notifier = container.read(activeSessionsProvider.notifier);
      final result = await notifier.connect(42, forceNew: true);
      expect(result.success, isTrue);
      final connectionId = result.connectionId!;
      final key = AcpSessionKey.of(
        hostId: 42,
        providerId: 'pi',
        bridgeId: 'bridge-1',
        acpSessionId: 'session-1',
      );

      notifier
        ..updateSessionNativeAcpFocus(
          connectionId,
          key: key,
          displayTitle: 'Pi',
        )
        ..updateSessionNativeAcpPreview(
          connectionId,
          'You: inspect this\nAgent: working on it',
        );

      final focused = notifier.getActiveConnection(connectionId)!;
      expect(
        fakeSshService.getSession(connectionId)!.activeNativeAcpSessionKey,
        key,
      );
      expect(focused.sessionTitle, 'Pi · native');
      expect(focused.preview, 'You: inspect this\nAgent: working on it');
      expect(focused.windowTitle, isNull);
      expect(focused.workingDirectory, isNull);

      notifier.updateSessionNativeAcpFocus(connectionId, key: null);
      expect(
        fakeSshService.getSession(connectionId)!.activeNativeAcpSessionKey,
        isNull,
      );
      final cleared = notifier.getActiveConnection(connectionId)!;
      expect(cleared.sessionTitle, isNot('Pi · native'));
      expect(cleared.preview, isNot('You: inspect this\nAgent: working on it'));
    });

    test('syncBackgroundStatus serializes queued updates', () async {
      final notifier = container.read(activeSessionsProvider.notifier);
      final firstCallStarted = Completer<void>();
      final releaseFirstCall = Completer<void>();
      var activeCalls = 0;
      var maxConcurrentCalls = 0;
      var updateCallCount = 0;

      await notifier.connect(7, forceNew: true);
      await Future<void>.delayed(Duration.zero);
      methodCalls.clear();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(_backgroundSshChannel, (call) async {
            if (call.method != 'updateStatus') {
              return null;
            }
            updateCallCount++;
            activeCalls++;
            if (activeCalls > maxConcurrentCalls) {
              maxConcurrentCalls = activeCalls;
            }
            if (updateCallCount == 1) {
              firstCallStarted.complete();
              await releaseFirstCall.future;
            }
            activeCalls--;
            return null;
          });

      final firstSync = notifier.syncBackgroundStatus();
      await firstCallStarted.future;
      final secondSync = notifier.syncBackgroundStatus();
      await Future<void>.delayed(Duration.zero);

      expect(updateCallCount, 1);

      releaseFirstCall.complete();
      await Future.wait<void>([firstSync, secondSync]);

      expect(updateCallCount, 2);
      expect(maxConcurrentCalls, 1);
    });

    test('removes sessions that close unexpectedly', () async {
      final notifier = container.read(activeSessionsProvider.notifier);

      final result = await notifier.connect(42, forceNew: true);
      expect(result.success, isTrue);
      expect(result.connectionId, isNotNull);

      final connectionId = result.connectionId!;
      fakeSshService.completeConnection(connectionId);
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      expect(notifier.getSession(connectionId), isNull);
      expect(container.read(activeSessionsProvider)[connectionId], isNull);
      expect(
        notifier.getConnectionAttempt(42)?.latestMessage,
        'Connection closed',
      );
    });

    test('a share-authorized exec reports a closed transport', () async {
      final notifier = container.read(activeSessionsProvider.notifier);
      final result = await notifier.connect(42, forceNew: true);
      final id = result.connectionId!;
      final session = notifier.getSession(id)!;
      when(
        () => fakeSshService
            .clientFor(id)
            .execute(
              any(),
              pty: any(named: 'pty'),
              cancelled: any(named: 'cancelled'),
            ),
      ).thenThrow(SSHStateError('Transport is closed'));
      await expectLater(
        session.executeWhileAuthorized('true', () => false),
        throwsA(isA<SSHStateError>()),
      );
      await pumpEventQueue();
      expect(notifier.getSession(id), isNull);
      expect(
        notifier.getConnectionAttempt(42)?.latestMessage,
        'Connection became unresponsive. Reconnect to continue.',
      );
    });

    test(
      'removes stale sessions when channel opens report a closed transport',
      () async {
        final notifier = container.read(activeSessionsProvider.notifier);

        final result = await notifier.connect(42, forceNew: true);
        expect(result.success, isTrue);
        expect(result.connectionId, isNotNull);

        final connectionId = result.connectionId!;
        final session = fakeSshService.getSession(connectionId)!;
        when(
          () => fakeSshService
              .clientFor(connectionId)
              .execute(any(), pty: any(named: 'pty')),
        ).thenThrow(SSHStateError('Transport is closed'));

        await expectLater(
          session.execute('true'),
          throwsA(isA<SSHStateError>()),
        );
        await Future<void>.delayed(Duration.zero);
        await Future<void>.delayed(Duration.zero);

        expect(notifier.getSession(connectionId), isNull);
        expect(container.read(activeSessionsProvider)[connectionId], isNull);
        expect(
          notifier.getConnectionAttempt(42)?.latestMessage,
          'Connection became unresponsive. Reconnect to continue.',
        );
      },
    );

    test('removes stale sessions when IPv6 browser forwards report a closed transport', () async {
      final notifier = container.read(activeSessionsProvider.notifier);

      final result = await notifier.connect(42, forceNew: true);
      expect(result.success, isTrue);
      expect(result.connectionId, isNotNull);

      final connectionId = result.connectionId!;
      final session = fakeSshService.getSession(connectionId)!;
      await pumpEventQueue();
      when(
        () => fakeSshService
            .clientFor(connectionId)
            .forwardLocal('remote.example.com', 80),
      ).thenThrow(SSHStateError('Transport is closed'));

      addTearDown(session.stopAllForwards);

      expect(
        await session.startLocalForward(
          portForwardId: 1,
          localHost: InternetAddress.loopbackIPv4.address,
          localPort: 0,
          remoteHost: 'remote.example.com',
          remotePort: 80,
        ),
        isTrue,
      );

      final activeTunnel = session.activeTunnels.single;
      expect(
        activeTunnel.browserHost,
        portForwardBrowserHostForPortForwardId(activeTunnel.portForwardId),
      );
      expect(activeTunnel.browserPort, activeTunnel.localPort);
      final socket = await Socket.connect(
        InternetAddress.loopbackIPv6,
        activeTunnel.browserPort!,
      );
      socket.destroy();
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);

      expect(notifier.getSession(connectionId), isNull);
      expect(container.read(activeSessionsProvider)[connectionId], isNull);
      expect(
        notifier.getConnectionAttempt(42)?.latestMessage,
        'Connection became unresponsive. Reconnect to continue.',
      );
    });

    for (final isLocal in [true, false]) {
      for (final ending in ['socket EOF', 'channel EOF', 'channel error']) {
        test(
          '${isLocal ? 'local' : 'reverse'} relay handles $ending',
          () async {
            final client = MockSshClient();
            final forward = _SingleCloseForwardChannel();
            final session = _testSession(client);
            final channelBytes = <int>[];
            final channelDone = Completer<void>();
            final channelSubscription = forward._sinkController.stream.listen(
              channelBytes.addAll,
              onDone: channelDone.complete,
            );
            late final Socket socket;
            if (isLocal) {
              when(() => client.forwardLocal('remote.example.com', 80))
                  .thenAnswer((_) async => forward);
              expect(
                await session.startLocalForward(
                  portForwardId: 1,
                  localHost: '127.0.0.1',
                  localPort: 0,
                  remoteHost: 'remote.example.com',
                  remotePort: 80,
                ),
                isTrue,
              );
              socket = await Socket.connect(
                '127.0.0.1',
                session.activeTunnels.single.localPort,
              );
            } else {
              final remoteForward = _MockRemoteForward();
              final connections = StreamController<SSHForwardChannel>();
              final targetServer = await ServerSocket.bind(
                InternetAddress.loopbackIPv4,
                0,
              );
              final accepted = Completer<Socket>();
              final subscription = targetServer.listen(accepted.complete);
              when(() => remoteForward.host).thenReturn('127.0.0.1');
              when(() => remoteForward.port).thenReturn(8022);
              when(() => remoteForward.connections)
                  .thenAnswer((_) => connections.stream);
              when(remoteForward.close).thenReturn(null);
              when(() => client.forwardRemote(host: '127.0.0.1', port: 8022))
                  .thenAnswer((_) async => remoteForward);
              expect(
                await session.startRemoteForward(
                  portForwardId: 1,
                  remoteHost: '127.0.0.1',
                  remotePort: 8022,
                  localHost: '127.0.0.1',
                  localPort: targetServer.port,
                ),
                isTrue,
              );
              connections.add(forward);
              socket = await accepted.future;
              addTearDown(() async {
                await connections.close();
                await subscription.cancel();
                await targetServer.close();
              });
            }
            addTearDown(() async {
              socket.destroy();
              await session.stopAllForwards();
              await forward.close();
              await channelSubscription.cancel();
            });
            final socketBytes = <int>[];
            final socketDone = Completer<void>();
            socket.listen(socketBytes.addAll, onDone: socketDone.complete);
            final request = List<int>.generate(128 * 1024, (i) => i % 251);
            final response = request.reversed.toList();
            if (ending == 'socket EOF') {
              socket.add(request);
              await socket.close();
              await channelDone.future.timeout(const Duration(seconds: 5));
              expect(channelBytes, request);
              expect(forward.destroyCalls, 0);
              await Future<void>.delayed(const Duration(milliseconds: 10));
              forward._streamController.add(Uint8List.fromList(response));
              await forward.closeIncoming();
              await socketDone.future.timeout(const Duration(seconds: 5));
              expect(socketBytes, response);
              expect(forward.sink.closeAttempts, 1);
            } else if (ending == 'channel EOF') {
              forward._streamController.add(Uint8List.fromList(request));
              await forward.closeIncoming();
              await socketDone.future.timeout(const Duration(seconds: 5));
              expect(socketBytes, request);
              expect(forward.destroyCalls, 0);
              await Future<void>.delayed(const Duration(milliseconds: 10));
              socket.add(response);
              await socket.close();
              await channelDone.future.timeout(const Duration(seconds: 5));
              expect(channelBytes, response);
              expect(forward.sink.closeAttempts, 1);
            } else {
              forward._streamController.addError(
                const SocketException('relay failed'),
              );
              await socketDone.future.timeout(const Duration(seconds: 5));
            }
            await _waitForCondition(() => forward.destroyCalls > 0);
            expect(forward.destroyCalls, 1);
            expect(forward.flushCalls, 0);
            if (ending == 'channel error') {
              expect(forward.sink.closeAttempts, 0);
            }
          },
        );
      }
    }

    test('stopping a reverse tunnel ends its accepted connections', () async {
      final client = MockSshClient();
      final forward = _SingleCloseForwardChannel();
      final session = _testSession(client);
      final remoteForward = _MockRemoteForward();
      final connections = StreamController<SSHForwardChannel>();
      final targetServer = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final accepted = Completer<Socket>();
      final subscription = targetServer.listen(accepted.complete);
      addTearDown(() async {
        await connections.close();
        await subscription.cancel();
        await targetServer.close();
        await forward.close();
      });
      when(() => remoteForward.host).thenReturn('127.0.0.1');
      when(() => remoteForward.port).thenReturn(8022);
      when(() => remoteForward.connections)
          .thenAnswer((_) => connections.stream);
      when(remoteForward.close).thenReturn(null);
      when(() => client.forwardRemote(host: '127.0.0.1', port: 8022))
          .thenAnswer((_) async => remoteForward);
      expect(
        await session.startRemoteForward(
          portForwardId: 1,
          remoteHost: '127.0.0.1',
          remotePort: 8022,
          localHost: '127.0.0.1',
          localPort: targetServer.port,
        ),
        isTrue,
      );
      connections.add(forward);
      // ignore: close_sinks, the relay owns closing this connection.
      final target = await accepted.future;
      final targetClosed = Completer<void>();
      target.listen(
        (_) {},
        onDone: targetClosed.complete,
        onError: (Object _) => targetClosed.complete(),
      );

      await session.stopForward(1);

      expect(forward.destroyCalls, 1);
      await targetClosed.future.timeout(const Duration(seconds: 5));
    });

    test('relay keeps the response direction after an immediate local EOF', () async {
      // The client half-closes its write side before the channel opens. That
      // EOF closes only the upload direction; the server's response must still
      // reach the socket, and the channel must not be destroyed on arrival.
      final socket = _PipeSocket();
      final forward = _SingleCloseForwardChannel();
      final opening = Completer<SSHForwardChannel>();
      final relay = relayPortForward(
        socket,
        () => opening.future,
        closeGrace: const Duration(milliseconds: 1),
      );
      await socket.incoming.close();
      await pumpEventQueue();
      expect(forward.destroyCalls, 0);

      opening.complete(forward);
      await pumpEventQueue();
      expect(forward.destroyCalls, 0);
      forward._streamController.add(Uint8List.fromList([7, 8, 9]));
      await pumpEventQueue();
      expect(socket.writtenBytes, [
        7,
        8,
        9,
      ], reason: 'the response reached the socket');
      expect(socket.addStreamCalls, 1);
      expect(socket.flushes, 0);
      expect(socket.tcpNoDelay, isTrue);

      await forward.closeIncoming();
      await relay.timeout(const Duration(seconds: 1));
      expect(forward.destroyCalls, 1);
    });

    for (final ending in ['stop', 'remote close']) {
      test(
        'relay $ending does not wait on a client that stopped reading',
        () async {
          final socket = _PipeSocket()..flushGate = Completer<void>();
          final forward = _SingleCloseForwardChannel();
          final stopped = Completer<void>();
          final relay = relayPortForward(
            socket,
            () => forward,
            stopped: stopped.future,
            closeGrace: const Duration(milliseconds: 1),
          );
          forward._streamController.add(Uint8List(16));
          await pumpEventQueue();
          expect(socket.writtenChunks, 1);
          expect(socket.flushes, 0);

          if (ending == 'stop') {
            stopped.complete();
          } else {
            await forward._sinkController.close();
          }
          await relay.timeout(const Duration(seconds: 1));

          expect(socket.destroyed, isTrue);
          expect(forward.destroyCalls, 1);
        },
      );
    }

    test(
      'relay stops reading the socket while the SSH window is full',
      () async {
        // A real dartssh2 channel: its upload loop sends one window and then
        // stops reading, and that pause must reach the local socket.
        const window = 4096;
        final sent = <SSHMessage>[];
        final controller = SSHChannelController(
          localId: 1,
          localMaximumPacketSize: window,
          localInitialWindowSize: 1 << 20,
          remoteId: 2,
          remoteInitialWindowSize: window,
          remoteMaximumPacketSize: window,
          sendMessage: sent.add,
        );
        final socket = _PipeSocket();
        final stopped = Completer<void>();
        final relay = relayPortForward(
          socket,
          () => SSHForwardChannel(controller.channel),
          stopped: stopped.future,
        );
        int sentBytes() => sent.whereType<SSH_Message_Channel_Data>().fold(
          0,
          (total, message) => total + message.data.length,
        );
        final upload = [
          for (var chunk = 0; chunk < 16; chunk++)
            Uint8List(window)..fillRange(0, window, chunk),
        ]..forEach(socket.incoming.add);
        await pumpEventQueue();

        expect(sentBytes(), window);
        expect(socket.pulledBytes, lessThanOrEqualTo(3 * window));

        controller.handleMessage(
          SSH_Message_Channel_Window_Adjust(
            recipientChannel: 1,
            bytesToAdd: 1 << 20,
          ),
        );
        await socket.incoming.close();
        await pumpEventQueue();

        expect(sentBytes(), 16 * window);
        expect(
          [
            for (final message in sent.whereType<SSH_Message_Channel_Data>())
              ...message.data,
          ],
          [for (final chunk in upload) ...chunk],
        );
        expect(sent.last, isA<SSH_Message_Channel_EOF>());
        stopped.complete();
        await relay;
      },
    );

    for (final scenario in [
      'closed sink',
      'sink closes during upload',
      'remote EOF',
      'socket EOF',
      'stop',
      'refused',
      'late open',
      'late refusal',
      'peer closes before open',
    ]) {
      test('Crashlytics local forward handles $scenario', () async {
        final client = MockSshClient();
        final forward = _SingleCloseForwardChannel();
        final opening = Completer<SSHForwardChannel>();
        final requested = Completer<void>();
        final uploaded = Completer<void>();
        if (scenario == 'sink closes during upload') {
          forward._sinkController.stream.listen((_) {
            if (uploaded.isCompleted) return;
            unawaited(forward._sinkController.close());
            uploaded.complete();
          });
        }
        final session = _testSession(client);
        when(() => client.forwardLocal('remote.example.com', 80))
            .thenAnswer((_) {
              requested.complete();
              return opening.future;
            });
        addTearDown(() async {
          await session.stopAllForwards();
          if (scenario == 'refused' ||
              scenario == 'late refusal' ||
              scenario == 'late open') {
            // The relay never listened to these channels' streams.
            await forward._streamController.stream.listen((_) {}).cancel();
          }
          await forward.close();
        });
        expect(
          await session.startLocalForward(
            portForwardId: 1,
            localHost: InternetAddress.loopbackIPv4.address,
            localPort: 0,
            remoteHost: 'remote.example.com',
            remotePort: 80,
          ),
          isTrue,
        );
        final socket = await Socket.connect(
          InternetAddress.loopbackIPv4,
          session.activeTunnels.single.localPort,
        );
        addTearDown(socket.destroy);
        final socketErrors = <Object>[];
        // Own both socket error paths immediately, including errors that
        // arrive while the test is coordinating channel closure.
        final socketDone = socket.done.then<void>(
          (_) {},
          onError: socketErrors.add,
        );
        final received = socket
            .handleError(socketErrors.add)
            .fold<List<int>>([], (bytes, chunk) => bytes..addAll(chunk));
        await requested.future;
        if (scenario == 'peer closes before open') {
          // The client's EOF closes only the upload direction, so the relay
          // still waits for the channel and for the server to finish.
          await socket.close();
          opening.complete(forward);
          await Future<void>.delayed(Duration.zero);
          await forward.closeIncoming();
        } else if (scenario == 'late open' || scenario == 'late refusal') {
          await session.stopForward(1).timeout(const Duration(seconds: 1));
          if (scenario == 'late open') {
            opening.complete(forward);
          } else {
            opening.completeError(SSHChannelOpenError(1, 'refused'));
          }
        } else if (scenario == 'refused') {
          opening.completeError(SSHChannelOpenError(1, 'refused'));
        } else {
          if (scenario == 'closed sink') {
            // Queue a real socket write while opening is pending. The pump
            // must discard it when the delivered channel's sink is closed.
            socket.add([1, 2, 3]);
            await socket.flush();
            await forward._sinkController.close();
          }
          opening.complete(forward);
          await Future<void>.delayed(Duration.zero);
          if (scenario == 'remote EOF') {
            forward._streamController.add(Uint8List.fromList([4, 5, 6]));
            await forward.closeIncoming();
          } else if (scenario == 'socket EOF') {
            await socket.close();
            await forward.closeIncoming();
          } else if (scenario == 'stop') {
            await session.stopForward(1).timeout(const Duration(seconds: 1));
          } else if (scenario != 'closed sink') {
            socket.add([1, 2, 3]);
            await socket.flush();
            if (scenario == 'sink closes during upload') {
              await uploaded.future.timeout(const Duration(seconds: 1));
              await forward.sink.done;
              socket.add([4, 5, 6]);
              await socket.flush();
            }
          }
        }
        final bytes = await received.timeout(const Duration(seconds: 1));
        await socket.close().then<void>((_) {}, onError: socketErrors.add);
        await socketDone;
        if (scenario == 'closed sink' ||
            scenario == 'sink closes during upload') {
          // All writes precede remote closure. The server may still have
          // unread request bytes when it closes, which can produce a reset
          // (macOS) or a broken pipe (Linux) even after its write side has
          // closed gracefully.
          expect(
            socketErrors,
            everyElement(
              isA<SocketException>().having(
                (error) => error.osError?.errorCode,
                'connection reset or broken pipe error code',
                isIn(
                  Platform.isWindows
                      ? const [10053, 10054]
                      : (Platform.isMacOS ? const [32, 54] : const [32, 104]),
                ),
              ),
            ),
          );
        } else {
          expect(socketErrors, isEmpty);
        }
        if (scenario == 'remote EOF') expect(bytes, [4, 5, 6]);
        if (scenario == 'closed sink') expect(forward.sink.addAttempts, 0);
        if (scenario == 'sink closes during upload') {
          expect(forward.sink.addAttempts, 1);
        }
        expect(forward.flushCalls, 0);
        expect(
          forward.sink.addStreamAttempts,
          scenario == 'sink closes during upload' ? 1 : 0,
        );
        if (scenario == 'stop' ||
            scenario == 'closed sink' ||
            scenario == 'sink closes during upload') {
          expect(forward.sink.closeAttempts, 0);
        }
        await _waitForCondition(
          () => scenario.contains('refus') || forward.destroyCalls == 1,
        );
        expect(forward.destroyCalls, scenario.contains('refus') ? 0 : 1);
      });
    }

    test(
      'removes stale sessions when remote forwards report a closed transport',
      () async {
        final notifier = container.read(activeSessionsProvider.notifier);

        final result = await notifier.connect(42, forceNew: true);
        expect(result.success, isTrue);
        expect(result.connectionId, isNotNull);

        final connectionId = result.connectionId!;
        final session = fakeSshService.getSession(connectionId)!;
        when(
          () => fakeSshService
              .clientFor(connectionId)
              .forwardRemote(host: '127.0.0.1', port: 8022),
        ).thenThrow(
          SSHStateError('Connection closed while waiting for channel open'),
        );

        expect(
          await session.startRemoteForward(
            portForwardId: 1,
            remoteHost: '127.0.0.1',
            remotePort: 8022,
            localHost: '127.0.0.1',
            localPort: 22,
          ),
          isFalse,
        );
        await Future<void>.delayed(Duration.zero);
        await Future<void>.delayed(Duration.zero);

        expect(notifier.getSession(connectionId), isNull);
        expect(container.read(activeSessionsProvider)[connectionId], isNull);
        expect(
          notifier.getConnectionAttempt(42)?.latestMessage,
          'Connection became unresponsive. Reconnect to continue.',
        );
      },
    );

    test('updateSessionTheme skips unchanged theme IDs', () async {
      final notifier = container.read(activeSessionsProvider.notifier);
      final notifications = <Map<int, SshConnectionState>>[];
      final subscription = container.listen<Map<int, SshConnectionState>>(
        activeSessionsProvider,
        (_, next) => notifications.add(next),
      );
      addTearDown(subscription.close);

      final result = await notifier.connect(42, forceNew: true);
      expect(result.success, isTrue);
      final connectionId = result.connectionId!;
      notifications.clear();

      notifier.updateSessionTheme(
        connectionId,
        monkey_themes.TerminalThemes.dracula.id,
        isDark: true,
      );
      expect(notifications, hasLength(1));
      notifications.clear();

      notifier.updateSessionTheme(
        connectionId,
        monkey_themes.TerminalThemes.dracula.id,
        isDark: true,
      );
      expect(notifications, isEmpty);
    });

    for (final reason in ['user', 'unexpected', 'disconnect_all']) {
      test(
        '$reason cleanup preserves a concurrent connection and logs once',
        () async {
          final notifier = container.read(activeSessionsProvider.notifier);
          final first = await notifier.connect(42, forceNew: true);
          final connectionId = first.connectionId!;
          final gate = Completer<void>();
          fakeSshService.disconnectGate = gate;
          final closing = switch (reason) {
            'user' => notifier.disconnect(connectionId),
            'unexpected' => notifier.handleUnexpectedDisconnect(
              connectionId,
              message: 'Connection lost',
            ),
            _ => notifier.disconnectAll(),
          };
          expect(container.read(activeSessionsProvider), isEmpty);
          final newest = await notifier.connect(42, forceNew: true);
          final attempt = notifier.getConnectionAttempt(42);
          await notifier.handleUnexpectedDisconnect(
            connectionId,
            message: 'Late duplicate',
          );
          gate.complete();
          await closing;

          expect(container.read(activeSessionsProvider), {
            newest.connectionId!: SshConnectionState.connected,
          });
          expect(
            notifier.getActiveConnections().single.connectionId,
            newest.connectionId,
          );
          expect(notifier.getConnectionAttempt(42), same(attempt));
          expect(telemetry.disconnectReasons, [reason]);
        },
      );
    }

    test(
      'disconnectAll clears active sessions and connection attempts',
      () async {
        final notifier = container.read(activeSessionsProvider.notifier);

        final result = await notifier.connect(42, forceNew: true);
        expect(result.success, isTrue);
        expect(notifier.getConnectionAttempt(42), isNotNull);

        await notifier.disconnectAll();

        expect(notifier.getActiveConnections(), isEmpty);
        expect(notifier.getConnectionAttempt(42), isNull);
        expect(container.read(activeSessionsProvider), isEmpty);
      },
    );

    test(
      'remembers which connections dropped while the app was away',
      () async {
        final notifier = container.read(activeSessionsProvider.notifier);
        final ids = [
          for (final host in [41, 42, 43])
            (await notifier.connect(host, forceNew: true)).connectionId!,
        ];
        await notifier.handleUnexpectedDisconnect(ids[0], message: 'Lost');
        notifier.isAway = true;
        await notifier.handleUnexpectedDisconnect(ids[1], message: 'Lost');
        await notifier.disconnect(ids[2]);
        notifier.isAway = false;
        expect(ids.where(notifier.wasLostWhileAway), [ids[1]]);
      },
    );

    test('probeActiveSessionsOnResume disconnects unresponsive sessions, keeps live ones, and coalesces concurrent calls', () async {
      final notifier = container.read(activeSessionsProvider.notifier);
      final liveResult = await notifier.connect(41, forceNew: true);
      final deadResult = await notifier.connect(42, forceNew: true);
      final liveId = liveResult.connectionId!;
      final deadId = deadResult.connectionId!;

      final liveClient =
          fakeSshService.getSession(liveId)!.client as MockSshClient;
      final deadClient =
          fakeSshService.getSession(deadId)!.client as MockSshClient;
      when(() => liveClient.isClosed).thenReturn(false);
      when(() => deadClient.isClosed).thenReturn(false);

      final livePing = Completer<void>();
      var livePings = 0;
      var deadPings = 0;
      when(liveClient.ping).thenAnswer((_) {
        livePings++;
        return livePing.future;
      });
      when(deadClient.ping).thenAnswer((_) {
        deadPings++;
        return Completer<void>().future;
      });

      final probe1 = notifier.probeActiveSessionsOnResume(
        timeout: const Duration(milliseconds: 30),
      );
      final probe2 = notifier.probeActiveSessionsOnResume(
        timeout: const Duration(milliseconds: 30),
      );
      livePing.complete();
      await Future.wait([probe1, probe2]);

      expect(livePings, 1);
      expect(deadPings, 1);
      expect(container.read(activeSessionsProvider), {
        liveId: SshConnectionState.connected,
      });
      expect(fakeSshService.getSession(liveId), isNotNull);
      expect(fakeSshService.getSession(deadId), isNull);
    });

    test('waitForResumeLivenessProbe awaits only matching host or connection probes', () async {
      final notifier = container.read(activeSessionsProvider.notifier);
      final targetResult = await notifier.connect(51, forceNew: true);
      final otherResult = await notifier.connect(52, forceNew: true);
      final targetId = targetResult.connectionId!;
      final otherId = otherResult.connectionId!;

      final targetClient =
          fakeSshService.getSession(targetId)!.client as MockSshClient;
      final otherClient =
          fakeSshService.getSession(otherId)!.client as MockSshClient;
      when(() => targetClient.isClosed).thenReturn(false);
      when(() => otherClient.isClosed).thenReturn(false);

      final targetPing = Completer<void>();
      final otherPing = Completer<void>();
      when(targetClient.ping).thenAnswer((_) => targetPing.future);
      when(otherClient.ping).thenAnswer((_) => otherPing.future);

      final probe = notifier.probeActiveSessionsOnResume();

      var targetWaitCompleted = false;
      final targetWait = notifier
          .waitForResumeLivenessProbe(hostId: 51, connectionId: targetId)
          .then((_) => targetWaitCompleted = true);
      var unrelatedWaitCompleted = false;
      final unrelatedWait = notifier
          .waitForResumeLivenessProbe(hostId: 99)
          .then((_) => unrelatedWaitCompleted = true);

      await Future<void>.delayed(Duration.zero);
      expect(unrelatedWaitCompleted, isTrue);
      expect(targetWaitCompleted, isFalse);

      // Completing target host's ping unblocks its waiter even while another
      // host's probe is still pending.
      targetPing.complete();
      await targetWait;
      expect(targetWaitCompleted, isTrue);

      otherPing.complete();
      await Future.wait([probe, unrelatedWait]);
    });
  });

  group('SshService', () {
    late SshService sshService;

    setUp(() {
      sshService = SshService();
    });

    test('getSession returns null for unknown host', () {
      expect(sshService.getSession(999), isNull);
    });

    test(
      'a cancelled project waiting for the host never starts a connection',
      () async {
        final repository = MockHostRepository();
        final lookup = Completer<Host?>();
        when(() => repository.getById(42)).thenAnswer((_) => lookup.future);
        final service = SshService(hostRepository: repository);
        final first = service.connectToHost(
          42,
          cancellationToken: SshConnectionCancellationToken(projectName: 'app'),
        );
        final token = SshConnectionCancellationToken(projectName: 'api');
        final second = service.connectToHost(42, cancellationToken: token);
        token.cancel();
        expect((await second).cancelled, isTrue);
        lookup.complete(null);
        await first;
        await pumpEventQueue();
        verify(() => repository.getById(42)).called(1);
        expect(service.sessions, isEmpty);
      },
    );

    for (final mode in ['monkey_mux', 'tmux', null]) {
      test(
        '$mode concurrent project opens share one handshake until the last close',
        () async {
          final host = _automaticForwardHost(enabled: false).copyWith(
            remoteMuxBackend: Value(mode),
            tmuxSessionName: Value(mode == null ? null : 'app'),
            terminalThemeLightId: const Value('host-light'),
            terminalThemeDarkId: const Value('host-dark'),
            projectDirectories: Value(
              encodeHostProjects(
                [
                  if (mode == null)
                    const HostProject(
                      name: 'app',
                      directory: '~/src/app',
                      themes: (light: 'app-light', dark: null),
                    ),
                  const HostProject(
                    name: 'api',
                    directory: '~/src/api',
                    themes: (light: null, dark: 'api-dark'),
                  ),
                ],
                primary: mode == null
                    ? inheritHostThemes
                    : (light: 'app-light', dark: null),
              ),
            ),
          );
          final repository = MockHostRepository();
          when(() => repository.getById(host.id)).thenAnswer((_) async => host);
          when(() => repository.updateLastConnected(host.id))
              .thenAnswer((_) async => true);
          // The fixture supplies just one socket. A second handshake fails.
          final fixture = await _AuthenticationFixture.create(
            hostname: host.hostname,
            keyBytes: [1, 3, 5],
            hostRepository: repository,
          );
          when(() => fixture.client.isClosed).thenReturn(false);
          final service = fixture.service;
          addTearDown(service.disconnectAll);
          final results = await Future.wait([
            for (final workspace in ['app', 'api'])
              service.connectToHost(
                host.id,
                cancellationToken: SshConnectionCancellationToken(
                  projectName: workspace,
                ),
              ),
          ]);
          final sessions = service.getSessionsForHost(host.id);
          expect(sessions, hasLength(2));
          expect(sessions.map((s) => s.project?.name), ['app', 'api']);
          expect(sessions.map((s) => s.terminalThemeLightId), [
            'app-light',
            'host-light',
          ]);
          expect(sessions.map((s) => s.terminalThemeDarkId), [
            'host-dark',
            'api-dark',
          ]);
          expect(
            sessions.last.loginDirectory,
            mode == null ? '~/src/api' : null,
          );
          expect(sessions.first.client, same(sessions.last.client));
          expect(
            sessions.first.monkeyMuxClientId,
            isNot(sessions.last.monkeyMuxClientId),
          );
          expect(
            sessions.first.getOrCreateTerminal(),
            isNot(same(sessions.last.getOrCreateTerminal())),
          );
          if (mode == null) {
            // Detecting tmux started inside a plain shell must not change
            // which project owns the live terminal.
            sessions.last
              ..remoteMuxBackend = RemoteMuxBackend.tmux
              ..remoteMuxSessionName = 'manual';
          }
          // Even with a sibling first in the pool, reopening api must select
          // the existing terminal. A borrowed result owns no extra channel.
          final reopened = await service.connectToHost(
            host.id,
            cancellationToken: SshConnectionCancellationToken(
              projectName: 'api',
            ),
          );
          expect(reopened.reusedConnection, isTrue);
          expect(reopened.connectionId, sessions.last.connectionId);
          await reopened.closeAll();
          expect(service.getSessionsForHost(host.id), hasLength(2));
          await results.first.closeAll();
          verifyNever(fixture.client.close);
          expect(
            service.getSession(results.last.connectionId!),
            same(sessions.last),
          );
          await service.disconnectAll();
          verify(fixture.client.close).called(1);
        },
      );
    }

    group('remote tunnel shutdown', () {
      late MockSshClient client;
      late _CapturingSshService service;
      late int hostId;
      late Completer<bool> reply;
      late SSHRemoteForward remote;
      var closed = false;

      Future<SshSession> open(String? project) async {
        final result = await service.connectToHost(
          hostId,
          cancellationToken: SshConnectionCancellationToken(
            projectName: project,
          ),
        );
        return service.getSession(result.connectionId!)!;
      }

      Future<void> forward(SshSession session) async {
        expect(
          await session.startRemoteForward(
            portForwardId: 5,
            remoteHost: '127.0.0.1',
            remotePort: 8022,
            localHost: '127.0.0.1',
            localPort: 3000,
          ),
          isTrue,
        );
      }

      setUp(() {
        final host = _automaticForwardHost(enabled: false).copyWith(
          projectDirectories: Value(
            encodeHostProjects([
              for (final name in ['app', 'api'])
                HostProject(name: name, directory: '/$name'),
            ]),
          ),
        );
        hostId = host.id;
        final repository = MockHostRepository();
        when(() => repository.getById(hostId)).thenAnswer((_) async => host);
        when(() => repository.updateLastConnected(hostId))
            .thenAnswer((_) async => true);

        closed = false;
        client = MockSshClient();
        when(() => client.isClosed).thenAnswer((_) => closed);
        when(client.close).thenAnswer((_) async {
          closed = true;
        });
        service = _CapturingSshService(
          hostRepository: repository,
          keyRepository: null,
        )..result = SshConnectionResult(success: true, client: client);
        addTearDown(service.disconnectAll);
        remote = SSHRemoteForward(client, '127.0.0.1', 8022, null);
        when(() => client.forwardRemote(host: remote.host, port: remote.port))
            .thenAnswer((_) async => remote);
        reply = Completer<bool>();
        when(() => client.cancelForwardRemote(remote))
            .thenAnswer((_) => reply.future);
      });

      for (final project in [null, 'app']) {
        test(
          'closing the ${project == null ? 'dedicated transport' : 'last project'} '
          'sends cancellation without waiting for a reply',
          () async {
            final session = await open(project);
            await forward(session);
            final pending = service.disconnect(session.connectionId);
            await Future<void>.delayed(Duration.zero);
            final closedBeforeReply = closed;
            if (project == null) {
              reply.complete(false);
            } else {
              reply.completeError(SSHStateError('client closed'));
            }
            await pending;
            verify(() => client.cancelForwardRemote(remote)).called(1);
            expect(closedBeforeReply, isTrue);
            expect(session.activeTunnels, isEmpty);
          },
        );
      }

      test(
        'a sibling project keeps the transport and waits for cancellation',
        () async {
          final session = await open('app');
          final sibling = await open('api');
          await forward(session);
          var disconnected = false;
          final pending = service.disconnect(session.connectionId).then((_) {
            disconnected = true;
          });
          await Future<void>.delayed(Duration.zero);
          final disconnectedBeforeReply = disconnected;
          reply.complete(true);
          await pending;
          verify(() => client.cancelForwardRemote(remote)).called(1);
          expect(disconnectedBeforeReply, isFalse);
          expect(service.getSession(sibling.connectionId), same(sibling));
          expect(closed, isFalse);
          await service.disconnect(sibling.connectionId);
          expect(closed, isTrue);
        },
      );
    });

    test(
      'sibling projects share exec capacity until the transport closes',
      () async {
        final host = _automaticForwardHost(enabled: false).copyWith(
          projectDirectories: Value(
            encodeHostProjects([
              for (final name in ['app', 'api', 'docs', 'web'])
                HostProject(name: name, directory: '/$name'),
            ]),
          ),
        );
        final repository = MockHostRepository();
        when(() => repository.getById(host.id)).thenAnswer((_) async => host);
        when(() => repository.updateLastConnected(host.id))
            .thenAnswer((_) async => true);
        final service = _CapturingSshService(
          hostRepository: repository,
          keyRepository: null,
        );
        addTearDown(service.disconnectAll);
        Future<SshSession> open(String? name) async {
          final client = MockSshClient();
          when(client.close).thenAnswer((_) async {});
          when(() => client.isClosed).thenReturn(false);
          service.result = SshConnectionResult(success: true, client: client);
          final result = await service.connectToHost(
            host.id,
            cancellationToken: SshConnectionCancellationToken(
              projectName: name,
            ),
          );
          return service.getSession(result.connectionId!)!;
        }

        final projects = [
          for (final project in host.projects) await open(project.name),
        ];
        final independent = await open(null);
        final started = <int>[];
        final gate = Completer<void>();
        final jobs = [
          for (final (i, session) in projects.indexed)
            session.runQueuedExec(() {
              started.add(i);
              return gate.future;
            }),
        ];
        final separate = independent.runQueuedExec(() async => started.add(4));
        await pumpEventQueue();
        final before = [...started];
        gate.complete();
        await Future.wait([...jobs, separate]);
        expect(before, [0, 1, 4]);
        expect(started, [0, 1, 4, 2, 3]);

        // A native chat leaves one command slot across all the projects.
        final native = MockSessionWithChannel();
        final nativeDone = Completer<void>();
        when(() => native.done).thenAnswer((_) => nativeDone.future);
        await projects[1].openNativeChatChannel(() async => native);
        final busy = Completer<void>();
        final active = projects[2].runQueuedExec(() => busy.future);
        final closed = expectLater(
          projects.first.runQueuedExec(() async => started.add(5)),
          throwsA(isA<SSHStateError>()),
        );
        final sibling = projects.last.runQueuedExec(() async => started.add(6));
        await service.disconnect(projects.first.connectionId);
        await pumpEventQueue();
        expect(started, [0, 1, 4, 2, 3]);
        busy.complete();
        await Future.wait([active, closed, sibling]);
        expect(started, [0, 1, 4, 2, 3, 6]);

        // Two native chats stay attached, but a third waiting for capacity
        // must not block either foreground or discovery commands.
        final second = MockSessionWithChannel();
        final secondDone = Completer<void>();
        when(() => second.done).thenAnswer((_) => secondDone.future);
        await projects[2].openNativeChatChannel(() async => second);
        final third = MockSessionWithChannel();
        final thirdDone = Completer<void>();
        when(() => third.done).thenAnswer((_) => thirdDone.future);
        final order = <String>[];
        final waiting = projects.last.openNativeChatChannel(() async {
          order.add('third');
          return third;
        });
        final release = Completer<void>();
        final probe = projects[1].runQueuedExec(() {
          order.add('probe');
          return release.future;
        });
        final discovery = projects.last.runQueuedExec(
          () async => order.add('discovery'),
          priority: SshExecPriority.low,
        );
        await pumpEventQueue();
        final duringProbe = [...order];
        release.complete();
        await pumpEventQueue();
        final beforeDetach = [...order];
        secondDone.complete();
        await pumpEventQueue();
        thirdDone.complete();
        await waiting;
        await Future.wait([probe, discovery]);
        expect(duringProbe, ['probe']);
        expect(beforeDetach, ['probe', 'discovery']);
        expect(order, ['probe', 'discovery', 'third']);

        // Side chats have their own single slot, even after the original owner
        // of the shared queue ID has disconnected.
        final side = MockSessionWithChannel();
        final sideDone = Completer<void>();
        when(() => side.done).thenAnswer((_) => sideDone.future);
        await projects[2].openSideChatChannel(() async => side);
        var opened = false;
        final next = projects.last.openSideChatChannel(() async {
          opened = true;
          return side;
        });
        await pumpEventQueue();
        expect(opened, isFalse);
        sideDone.complete();
        await next;
        expect(opened, isTrue);
        nativeDone.complete();
        await pumpEventQueue();
      },
    );

    test('a project adopts an unused restored connection and shares it with siblings', () async {
      final host = _automaticForwardHost(enabled: false).copyWith(
        projectDirectories: const Value(
          '[{"name":"app","directory":"/app"},{"name":"api","directory":"/api","themes":{"dark":"iterm2-nord"}}]',
        ),
      );
      final repository = MockHostRepository();
      when(() => repository.getById(host.id)).thenAnswer((_) async => host);
      when(() => repository.updateLastConnected(host.id))
          .thenAnswer((_) async => true);
      final service = _CapturingSshService(
        hostRepository: repository,
        keyRepository: null,
      );
      addTearDown(service.disconnectAll);
      final client = MockSshClient();
      when(client.close).thenAnswer((_) async {});
      when(() => client.isClosed).thenReturn(false);
      service.result = SshConnectionResult(success: true, client: client);
      final restored = await service.connectToHost(
        host.id,
        cancellationToken: SshConnectionCancellationToken.forAutoRestore(
          expectedHostIdentity: computeOpenHostRestoreIdentity(host),
        ),
      );
      expect(restored.success, isTrue);
      final session = service.getSession(restored.connectionId!)!;
      expect(session.project, isNull);
      // Any additional SSH handshake would now fail.
      service.result = const SshConnectionResult(success: false);
      Future<SshConnectionResult> open(String name) => service.connectToHost(
        host.id,
        cancellationToken: SshConnectionCancellationToken(projectName: name),
      );
      session.remoteMuxSessionName = 'elsewhere';
      expect((await open('app')).success, isFalse);
      session.remoteMuxSessionName = null;
      final api = await open('api');
      expect(api.connectionId, restored.connectionId);
      expect(api.reusedConnection, isTrue);
      expect(session.loginDirectory, '/api');
      expect(session.terminalThemeDarkId, 'iterm2-nord');
      final app = await open('app');
      expect(app.success, isTrue);
      expect(app.connectionId, isNot(api.connectionId));
      expect(service.getSessionsForHost(host.id), hasLength(2));
      await api.closeAll();
      verifyNever(client.close);
      await app.closeAll();
      verify(client.close).called(1);
    });

    for (final mode in ['monkey_mux', 'tmux', null]) {
      test(
        '$mode projects added after connecting reuse the existing host SSH connection',
        () async {
          var host = _automaticForwardHost(enabled: false).copyWith(
            remoteMuxBackend: Value(mode),
            tmuxSessionName: Value(mode == null ? null : 'app'),
          );
          final repository = MockHostRepository();
          when(() => repository.getById(host.id)).thenAnswer((_) async => host);
          when(() => repository.updateLastConnected(host.id))
              .thenAnswer((_) async => true);
          final service = _CapturingSshService(
            hostRepository: repository,
            keyRepository: null,
          );
          addTearDown(service.disconnectAll);
          final client = MockSshClient();
          when(client.close).thenAnswer((_) async {});
          when(() => client.isClosed).thenReturn(false);
          service.result = SshConnectionResult(success: true, client: client);

          final initial = await service.connectToHost(host.id);
          expect(initial.success, isTrue);
          final firstSession = service.getSession(initial.connectionId!)!;
          expect(firstSession.project, isNull);
          if (mode != null) {
            firstSession
              ..remoteMuxBackend = host.projectBackend
              ..remoteMuxSessionName = 'app';
          }

          // Add a project after connecting (e.g., via SFTP viewer).
          host = host.copyWith(
            projectDirectories: const Value(
              '[{"name":"api","directory":"/src/api"}]',
            ),
          );
          // Any second SSH handshake must fail.
          service.result = const SshConnectionResult(
            success: false,
            error: 'unexpected second SSH connection',
          );

          final api = await service.connectToHost(
            host.id,
            cancellationToken: SshConnectionCancellationToken(
              projectName: 'api',
            ),
          );
          expect(api.success, isTrue);
          expect(api.client, same(client));
          expect(api.connectionId, isNot(initial.connectionId));
          final apiSession = service.getSession(api.connectionId!)!;
          expect(apiSession.client, same(client));
          expect(apiSession.project?.name, 'api');
          expect(apiSession.loginDirectory, mode == null ? '/src/api' : null);

          if (mode != null) {
            expect(firstSession.project?.name, 'app');
            expect(api.promotedProjectIds, [initial.connectionId]);
            final resumed = await service.connectToHost(
              host.id,
              cancellationToken: SshConnectionCancellationToken(
                projectName: 'app',
              ),
            );
            expect(resumed.success, isTrue);
            expect(resumed.reusedConnection, isTrue);
            expect(resumed.connectionId, initial.connectionId);
          } else {
            expect(firstSession.project, isNull);
            expect(api.promotedProjectIds, isEmpty);
          }

          await api.closeAll();
          verifyNever(client.close);
          expect(service.getSession(initial.connectionId!), same(firstSession));
          await initial.closeAll();
          verify(client.close).called(1);
        },
      );
    }

    test('pre-project forwarding holds and changed credentials never share transports with later projects', () async {
      var host = _automaticForwardHost(enabled: false).copyWith(
        password: const Value('old'),
        remoteMuxBackend: const Value('monkey_mux'),
        tmuxSessionName: const Value('app'),
      );
      final repository = MockHostRepository();
      when(() => repository.getById(host.id)).thenAnswer((_) async => host);
      when(() => repository.updateLastConnected(host.id))
          .thenAnswer((_) async => true);
      final service = _CapturingSshService(
        hostRepository: repository,
        keyRepository: null,
      );
      addTearDown(service.disconnectAll);
      Future<SshConnectionResult> open({
        SshConnectionCancellationToken? token,
      }) {
        final client = MockSshClient();
        when(client.close).thenAnswer((_) async {});
        when(() => client.isClosed).thenReturn(false);
        service.result = SshConnectionResult(success: true, client: client);
        return service.connectToHost(host.id, cancellationToken: token);
      }

      // A link hold opened before projects existed must stay isolated.
      final link = await open(token: SshConnectionCancellationToken.forLink());
      expect(link.success, isTrue);
      final normal = await open();
      expect(normal.success, isTrue);
      expect(normal.client, isNot(same(link.client)));

      // Add a project and change credentials; neither pre-project login
      // may be reused.
      host = host.copyWith(
        password: const Value('new'),
        projectDirectories: const Value(
          '[{"name":"api","directory":"/src/api"}]',
        ),
      );
      final project = await open(
        token: SshConnectionCancellationToken(projectName: 'api'),
      );
      expect(project.success, isTrue);
      expect(project.client, isNot(same(link.client)));
      expect(project.client, isNot(same(normal.client)));
    });

    test('syncHostProjects promotes pre-project mux sessions and ignores independent ones', () async {
      final host = _automaticForwardHost(enabled: false).copyWith(
        remoteMuxBackend: const Value('monkey_mux'),
        tmuxSessionName: const Value('app'),
        projectDirectories: const Value(
          '[{"name":"api","directory":"/src/api"}]',
        ),
      );
      final identity = computeOpenHostRestoreIdentity(host);
      final preProject =
          SshSession(
              connectionId: 1,
              hostId: host.id,
              client: MockSshClient(),
              config: const SshConnectionConfig(
                hostname: 'example.com',
                port: 22,
                username: 'tester',
              ),
              connectedHostIdentity: identity,
              canShareWithProjects: true,
            )
            ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
            ..remoteMuxSessionName = 'app';
      final independent =
          SshSession(
              connectionId: 2,
              hostId: host.id,
              client: MockSshClient(),
              config: const SshConnectionConfig(
                hostname: 'example.com',
                port: 22,
                username: 'tester',
              ),
              connectedHostIdentity: identity,
            )
            ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
            ..remoteMuxSessionName = 'app';
      final notifier = _FixedSessionsNotifier([preProject, independent]);
      final container = ProviderContainer(
        overrides: [activeSessionsProvider.overrideWith(() => notifier)],
      );
      addTearDown(container.dispose);
      container.read(activeSessionsProvider);
      final events = <ActiveSessionConnectedEvent>[];
      notifier
        ..addLifecycleListener((event) {
          if (event is ActiveSessionConnectedEvent) events.add(event);
        })
        ..syncHostProjects(host, useHostThemeOverrides: true);

      expect(preProject.project?.name, 'app');
      expect(preProject.projectBackend, RemoteMuxBackend.monkeyMux);
      expect(independent.project, isNull);
      expect(events, hasLength(1));
      expect(events.single.connectionId, 1);
      expect(
        events.single.projectIdentity,
        projectRestoreIdentity(host.projects.first, host.projectBackend),
      );
    });

    test(
      'project reuse compares automatic credentials, ignoring key labels',
      () async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final keys = KeyRepository(db, SecretEncryptionService.forTesting());
        final id = await keys.insert(
          SshKeysCompanion.insert(
            name: 'before',
            keyType: 'ed25519',
            publicKey: 'public',
            privateKey: 'private',
          ),
        );
        final host = _automaticForwardHost(enabled: false).copyWith(
          projectDirectories: const Value(
            '[{"name":"app","directory":"/app"},{"name":"api","directory":"/api"}]',
          ),
        );
        final hosts = MockHostRepository();
        when(() => hosts.getById(host.id)).thenAnswer((_) async => host);
        when(() => hosts.updateLastConnected(host.id))
            .thenAnswer((_) async => true);
        final service = _CapturingSshService(
          hostRepository: hosts,
          keyRepository: keys,
        );
        addTearDown(service.disconnectAll);
        Future<SshConnectionResult> open(String name) {
          final client = MockSshClient();
          when(client.close).thenAnswer((_) async {});
          when(() => client.isClosed).thenReturn(false);
          service.result = SshConnectionResult(success: true, client: client);
          return service.connectToHost(
            host.id,
            cancellationToken: SshConnectionCancellationToken(
              projectName: name,
            ),
          );
        }

        final app = await open('app');
        final renamed = (await keys.getById(id))!.copyWith(name: 'after');
        await keys.update(renamed);
        final api = await open('api');
        expect(app.client, isNotNull);
        expect(api.client, same(app.client));
        await keys.update(
          renamed.copyWith(passphrase: const Value('different')),
        );
        final changed = await open('api');
        expect(changed.client, isNotNull);
        expect(changed.client, isNot(same(api.client)));
        expect(changed.connectionId, isNot(api.connectionId));
      },
    );

    test('projects do not reuse changed credentials, closed clients or ordinary connections', () async {
      var host = _automaticForwardHost(enabled: false).copyWith(
        password: const Value('old'),
        remoteMuxBackend: const Value('monkey_mux'),
        tmuxSessionName: const Value('app'),
        projectDirectories: const Value(
          '[{"name":"api","directory":"~/src/api"}]',
        ),
      );
      final repository = MockHostRepository();
      when(() => repository.getById(host.id)).thenAnswer((_) async => host);
      when(() => repository.updateLastConnected(host.id))
          .thenAnswer((_) async => true);
      final service = _CapturingSshService(
        hostRepository: repository,
        keyRepository: null,
      );
      addTearDown(service.disconnectAll);
      Future<MockSshClient> open(String? workspace) async {
        final client = MockSshClient();
        when(client.close).thenAnswer((_) async {});
        when(() => client.isClosed).thenReturn(false);
        service.result = SshConnectionResult(success: true, client: client);
        final result = await service.connectToHost(
          host.id,
          cancellationToken: SshConnectionCancellationToken(
            projectName: workspace,
          ),
        );
        expect(result.client, same(client));
        return client;
      }

      await open(null);
      final first = await open('app');
      when(() => first.isClosed).thenReturn(true);
      await open('api');
      host = host.copyWith(password: const Value('new'));
      await open('app');
      await open(null);
      var jump = _automaticForwardHost(
        enabled: false,
        id: 73,
      ).copyWith(hostname: 'gateway');
      when(() => repository.getById(jump.id)).thenAnswer((_) async => jump);
      host = host.copyWith(jumpHostId: Value(jump.id));
      await open('app');
      jump = jump.copyWith(hostname: 'other-gateway');
      await open('app');
      expect(service.capturedConfig?.jumpHost?.hostname, 'other-gateway');
      service.capturedConfig = null;
      final missing = await service.connectToHost(
        host.id,
        cancellationToken: SshConnectionCancellationToken(
          projectName: 'removed',
        ),
      );
      expect(missing.success, isFalse);
      expect(missing.error, contains('project'));
      expect(service.capturedConfig, isNull);
    });

    test('connectToHost fails without host repository', () async {
      final result = await sshService.connectToHost(1);

      expect(result.success, isFalse);
      expect(result.error, 'Host repository not available');
    });

    for (final demo in [false, true]) {
      test(
        'timestamp failure preserves ${demo ? 'demo' : 'authenticated'} session',
        () async {
          final host = _automaticForwardHost(enabled: false).copyWith(
            label: demo ? 'App Review Demo · Timestamp' : 'Timestamp',
            tags: const Value('app-review,demo'),
          );
          final repository = MockHostRepository();
          final timestamp = Completer<bool>();
          when(() => repository.getById(host.id)).thenAnswer((_) async => host);
          when(() => repository.updateLastConnected(host.id))
              .thenAnswer((_) => timestamp.future);
          final service = demo
              ? SshService(hostRepository: repository)
              : (await _AuthenticationFixture.create(
                  hostname: host.hostname,
                  keyBytes: [1, 3, 5],
                  hostRepository: repository,
                )).service;
          addTearDown(service.disconnectAll);

          final result = await service.connectToHost(host.id);
          expect(result.success, isTrue);
          expect(timestamp.isCompleted, isFalse);
          expect(result.connectionId, isNotNull);
          expect(
            service.getSession(result.connectionId!)?.client,
            same(result.client),
          );
          timestamp.completeError(Exception('timestamp write failed'));
          await pumpEventQueue();
          expect(service.getSession(result.connectionId!), isNotNull);
          verify(() => repository.updateLastConnected(host.id)).called(1);
        },
      );
    }

    for (final failClose in [false, true]) {
      test(
        'bulk shutdown preserves new sessions when close fails: $failClose',
        () async {
          final repository = MockHostRepository();
          when(() => repository.getById(any()))
              .thenAnswer((_) async => _automaticForwardHost(enabled: false));
          when(() => repository.updateLastConnected(any()))
              .thenAnswer((_) async => true);
          final service = _CapturingSshService(
            hostRepository: repository,
            keyRepository: null,
          );
          addTearDown(service.disconnectAll);
          final clients = List.generate(3, (_) => MockSshClient());
          final closing = Completer<void>();
          final started = Completer<void>();
          when(clients[0].close).thenAnswer((_) {
            started.complete();
            return closing.future;
          });
          for (final client in clients.skip(1)) {
            when(client.close).thenAnswer((_) async {});
          }
          service.result = SshConnectionResult(
            success: true,
            client: clients[0],
          );
          final first = await service.connectToHost(42);
          service.result = SshConnectionResult(
            success: true,
            client: clients[1],
          );
          final second = await service.connectToHost(42);
          final failure = StateError('close failed');
          final stopped = expectLater(
            service.disconnectAll(),
            failClose ? throwsA(same(failure)) : completes,
          );
          await started.future;
          expect(service.sessions, isEmpty);
          await service.disconnect(second.connectionId!);
          service.result = SshConnectionResult(
            success: true,
            client: clients[2],
          );
          final newest = await service.connectToHost(42);
          if (failClose) {
            closing.completeError(failure);
          } else {
            closing.complete();
          }
          await stopped;

          expect(service.getSession(first.connectionId!), isNull);
          expect(service.getSession(second.connectionId!), isNull);
          expect(service.sessions.keys, [newest.connectionId]);
          verify(clients[0].close).called(1);
          verify(clients[1].close).called(1);
          verifyNever(clients[2].close);
        },
      );
    }

    for (final asynchronous in [false, true]) {
      test(
        'session close handles ${asynchronous ? 'async' : 'sync'} disconnected transport EOF',
        () async {
          final client = MockSshClient();
          final dependent = MockSshClient();
          final error = SSHStateError('Transport is closed');
          final stack = StackTrace.fromString(
            '#0 SSHTransport.sendPacket\n#1 SSHChannelController._sendEOFIfNeeded\n#2 SSHClient._closeChannels',
          );
          when(client.close).thenAnswer((_) {
            if (asynchronous) return Future<void>.error(error, stack);
            Error.throwWithStackTrace(error, stack);
          });
          when(dependent.close).thenAnswer((_) async {});
          final session = SshSession(
            connectionId: 1,
            hostId: 42,
            client: client,
            dependentClients: [dependent],
            config: const SshConnectionConfig(
              hostname: 'host',
              port: 22,
              username: 'tester',
            ),
          );
          await session.close();
          verify(client.close).called(1);
          verify(dependent.close).called(1);
        },
      );
    }

    test('session close still reports unrelated SSH state failures', () async {
      final client = MockSshClient();
      final error = SSHStateError('Unexpected state');
      when(client.close).thenAnswer((_) => Future<void>.error(error));
      final session = SshSession(
        connectionId: 1,
        hostId: 42,
        client: client,
        config: const SshConnectionConfig(
          hostname: 'host',
          port: 22,
          username: 'tester',
        ),
      );
      await expectLater(session.close(), throwsA(same(error)));
    });

    for (final failureIndex in [0, 1]) {
      test(
        'closeAll closes every client when client $failureIndex fails',
        () async {
          final clients = List.generate(3, (_) => MockSshClient());
          final failure = StateError('client close failed');
          for (final client in clients) {
            when(client.close).thenAnswer((_) async {});
          }
          when(clients[failureIndex].close).thenThrow(failure);
          final result = SshConnectionResult(
            success: true,
            client: clients[0],
            dependentClients: clients.sublist(1),
          );
          await expectLater(result.closeAll(), throwsA(same(failure)));
          for (final client in clients) {
            verify(client.close).called(1);
          }
        },
      );
    }

    test('connectToHost fails when host not found', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final encryptionService = SecretEncryptionService.forTesting();
      final hostRepo = HostRepository(db, encryptionService);
      final keyRepo = KeyRepository(db, encryptionService);
      final service = SshService(
        hostRepository: hostRepo,
        keyRepository: keyRepo,
      );

      final result = await service.connectToHost(999);

      expect(result.success, isFalse);
      expect(result.error, 'Host not found');

      await db.close();
    });

    test('connectToHost uses Auto keys when host has no password', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final encryptionService = SecretEncryptionService.forTesting();
      final hostRepo = HostRepository(db, encryptionService);
      final keyRepo = KeyRepository(db, encryptionService);
      final service = _CapturingSshService(
        hostRepository: hostRepo,
        keyRepository: keyRepo,
      );

      await keyRepo.insert(
        SshKeysCompanion.insert(
          name: 'Auto Key 1',
          keyType: 'ed25519',
          publicKey: 'ssh-ed25519 AAAA...',
          privateKey: 'key-material-1',
        ),
      );
      await keyRepo.insert(
        SshKeysCompanion.insert(
          name: 'Auto Key 2',
          keyType: 'rsa',
          publicKey: 'ssh-rsa BBBB...',
          privateKey: 'key-material-2',
        ),
      );
      final hostId = await db
          .into(db.hosts)
          .insert(
            HostsCompanion.insert(
              label: 'Auto Host',
              hostname: '10.0.0.10',
              username: 'admin',
            ),
          );

      await service.connectToHost(hostId);

      final config = service.capturedConfig;
      expect(config, isNotNull);
      expect(config!.privateKey, isNull);
      expect(config.identityKeys, hasLength(2));
    });

    test('connectToHost migrates legacy plaintext Auto keys', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final encryptionService = SecretEncryptionService.forTesting();
      final hostRepo = HostRepository(db, encryptionService);
      final keyRepo = KeyRepository(db, encryptionService);
      final service = _CapturingSshService(
        hostRepository: hostRepo,
        keyRepository: keyRepo,
      );

      const privateKey = 'legacy-key-material';
      final keyId = await db
          .into(db.sshKeys)
          .insert(
            SshKeysCompanion.insert(
              name: 'Legacy Auto Key',
              keyType: 'ed25519',
              publicKey: 'ssh-ed25519 AAAA...',
              privateKey: privateKey,
            ),
          );
      final hostId = await db
          .into(db.hosts)
          .insert(
            HostsCompanion.insert(
              label: 'Auto Host',
              hostname: '10.0.0.12',
              username: 'admin',
            ),
          );

      await service.connectToHost(hostId);

      final config = service.capturedConfig;
      expect(config, isNotNull);
      expect(config!.identityKeys, hasLength(1));
      expect(config.identityKeys!.single.privateKey, privateKey);

      final rawKey = await (db.select(
        db.sshKeys,
      )..where((k) => k.id.equals(keyId))).getSingle();
      expect(rawKey.privateKey, startsWith('ENCv1:'));
      expect(rawKey.privateKey, isNot(privateKey));
    });

    test('connectToHost skips unreadable Auto keys', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final encryptionService = SecretEncryptionService.forTesting();
      final hostRepo = HostRepository(db, encryptionService);
      final keyRepo = KeyRepository(db, encryptionService);
      final service = _CapturingSshService(
        hostRepository: hostRepo,
        keyRepository: keyRepo,
      );

      await db
          .into(db.sshKeys)
          .insert(
            SshKeysCompanion.insert(
              name: 'Unreadable Auto Key',
              keyType: 'ed25519',
              publicKey: 'ssh-ed25519 BAD',
              privateKey: _structurallyValidInvalidEncryptedSecret(),
            ),
          );
      await keyRepo.insert(
        SshKeysCompanion.insert(
          name: 'Readable Auto Key',
          keyType: 'ed25519',
          publicKey: 'ssh-ed25519 GOOD',
          privateKey: 'readable-key-material',
        ),
      );
      final hostId = await db
          .into(db.hosts)
          .insert(
            HostsCompanion.insert(
              label: 'Auto Host',
              hostname: '10.0.0.14',
              username: 'admin',
            ),
          );

      await service.connectToHost(hostId);

      final config = service.capturedConfig;
      expect(config, isNotNull);
      expect(config!.identityKeys, hasLength(1));
      expect(config.identityKeys!.single.name, 'Readable Auto Key');
    });

    test(
      'connectToHost fails during preflight for unreadable explicit key',
      () async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final encryptionService = SecretEncryptionService.forTesting();
        final hostRepo = HostRepository(db, encryptionService);
        final keyRepo = KeyRepository(db, encryptionService);
        final service = _CapturingSshService(
          hostRepository: hostRepo,
          keyRepository: keyRepo,
        );

        final keyId = await db
            .into(db.sshKeys)
            .insert(
              SshKeysCompanion.insert(
                name: 'Unreadable Explicit Key',
                keyType: 'ed25519',
                publicKey: 'ssh-ed25519 BAD',
                privateKey: _structurallyValidInvalidEncryptedSecret(),
              ),
            );
        final hostId = await db
            .into(db.hosts)
            .insert(
              HostsCompanion.insert(
                label: 'Explicit Key Host',
                hostname: '10.0.0.15',
                username: 'admin',
                keyId: Value(keyId),
              ),
            );

        final result = await service.connectToHost(hostId);

        expect(result.success, isFalse);
        expect(
          result.error,
          'Connection setup failed. Check saved credentials and try again.',
        );
        expect(service.capturedConfig, isNull);
      },
    );

    test('connectToHost caps Auto keys to avoid auth lockout', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final encryptionService = SecretEncryptionService.forTesting();
      final hostRepo = HostRepository(db, encryptionService);
      final keyRepo = KeyRepository(db, encryptionService);
      final service = _CapturingSshService(
        hostRepository: hostRepo,
        keyRepository: keyRepo,
      );

      for (var i = 0; i < 7; i++) {
        await keyRepo.insert(
          SshKeysCompanion.insert(
            name: 'Auto Key $i',
            keyType: 'ed25519',
            publicKey: 'ssh-ed25519 KEY$i',
            privateKey: 'key-material-$i',
          ),
        );
      }
      final hostId = await db
          .into(db.hosts)
          .insert(
            HostsCompanion.insert(
              label: 'Auto Host',
              hostname: '10.0.0.13',
              username: 'admin',
            ),
          );

      await service.connectToHost(hostId);

      final config = service.capturedConfig;
      expect(config, isNotNull);
      expect(config!.identityKeys, hasLength(5));
      expect(config.identityKeys!.map((key) => key.name).toList(), [
        'Auto Key 0',
        'Auto Key 1',
        'Auto Key 2',
        'Auto Key 3',
        'Auto Key 4',
      ]);
    });

    test(
      'connectToHost fetches Auto keys once for host and jump host',
      () async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final encryptionService = SecretEncryptionService.forTesting();
        final hostRepo = HostRepository(db, encryptionService);
        final keyRepo = _CountingKeyRepository(db, encryptionService);
        final service = _CapturingSshService(
          hostRepository: hostRepo,
          keyRepository: keyRepo,
        );

        final jumpHostId = await db
            .into(db.hosts)
            .insert(
              HostsCompanion.insert(
                label: 'Jump Host',
                hostname: '10.0.0.20',
                username: 'jump',
              ),
            );
        final hostId = await db
            .into(db.hosts)
            .insert(
              HostsCompanion.insert(
                label: 'Target Host',
                hostname: '10.0.0.21',
                username: 'target',
                jumpHostId: Value(jumpHostId),
              ),
            );
        await keyRepo.insert(
          SshKeysCompanion.insert(
            name: 'Auto Key 1',
            keyType: 'ed25519',
            publicKey: 'ssh-ed25519 AAAA...',
            privateKey: 'key-material-1',
          ),
        );
        await keyRepo.insert(
          SshKeysCompanion.insert(
            name: 'Auto Key 2',
            keyType: 'rsa',
            publicKey: 'ssh-rsa BBBB...',
            privateKey: 'key-material-2',
          ),
        );

        await service.connectToHost(hostId);

        final config = service.capturedConfig;
        expect(config, isNotNull);
        expect(config!.identityKeys, hasLength(2));
        expect(config.jumpHost, isNotNull);
        expect(config.jumpHost!.identityKeys, hasLength(2));
        expect(keyRepo.getAllCallCount, 1);
      },
    );

    test('connectToHost keeps explicit key override', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final encryptionService = SecretEncryptionService.forTesting();
      final hostRepo = HostRepository(db, encryptionService);
      final keyRepo = KeyRepository(db, encryptionService);
      final service = _CapturingSshService(
        hostRepository: hostRepo,
        keyRepository: keyRepo,
      );

      final selectedKeyId = await keyRepo.insert(
        SshKeysCompanion.insert(
          name: 'Selected Key',
          keyType: 'ed25519',
          publicKey: 'ssh-ed25519 CCCC...',
          privateKey: 'selected-key-material',
        ),
      );
      await keyRepo.insert(
        SshKeysCompanion.insert(
          name: 'Other Key',
          keyType: 'rsa',
          publicKey: 'ssh-rsa DDDD...',
          privateKey: 'other-key-material',
        ),
      );
      final hostId = await db
          .into(db.hosts)
          .insert(
            HostsCompanion.insert(
              label: 'Pinned Key Host',
              hostname: '10.0.0.11',
              username: 'root',
              keyId: Value(selectedKeyId),
            ),
          );

      await service.connectToHost(hostId);

      final config = service.capturedConfig;
      expect(config, isNotNull);
      expect(config!.privateKey, 'selected-key-material');
      expect(config.identityKeys, isNull);
    });

    test(
      'connectToHost falls back to Auto keys when selected key is missing',
      () async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final encryptionService = SecretEncryptionService.forTesting();
        final hostRepo = HostRepository(db, encryptionService);
        final keyRepo = _CountingKeyRepository(
          db,
          encryptionService,
          returnNullOnGetById: true,
        );
        final service = _CapturingSshService(
          hostRepository: hostRepo,
          keyRepository: keyRepo,
        );

        final selectedKeyId = await keyRepo.insert(
          SshKeysCompanion.insert(
            name: 'Selected Key',
            keyType: 'ed25519',
            publicKey: 'ssh-ed25519 CCCC...',
            privateKey: 'selected-key-material',
          ),
        );
        await keyRepo.insert(
          SshKeysCompanion.insert(
            name: 'Auto Key',
            keyType: 'rsa',
            publicKey: 'ssh-rsa DDDD...',
            privateKey: 'auto-key-material',
          ),
        );
        final hostId = await db
            .into(db.hosts)
            .insert(
              HostsCompanion.insert(
                label: 'Pinned Key Host',
                hostname: '10.0.0.30',
                username: 'root',
                keyId: Value(selectedKeyId),
              ),
            );

        await service.connectToHost(hostId);

        final config = service.capturedConfig;
        expect(config, isNotNull);
        expect(config!.privateKey, isNull);
        expect(config.identityKeys, hasLength(2));
      },
    );

    test('connectToHost falls back to Auto keys for jump host when selected key is missing', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final encryptionService = SecretEncryptionService.forTesting();
      final hostRepo = HostRepository(db, encryptionService);
      final keyRepo = _CountingKeyRepository(
        db,
        encryptionService,
        returnNullOnGetById: true,
      );
      final service = _CapturingSshService(
        hostRepository: hostRepo,
        keyRepository: keyRepo,
      );

      final selectedJumpKeyId = await keyRepo.insert(
        SshKeysCompanion.insert(
          name: 'Selected Jump Key',
          keyType: 'ed25519',
          publicKey: 'ssh-ed25519 EEEE...',
          privateKey: 'selected-jump-key-material',
        ),
      );
      await keyRepo.insert(
        SshKeysCompanion.insert(
          name: 'Auto Key',
          keyType: 'rsa',
          publicKey: 'ssh-rsa FFFF...',
          privateKey: 'auto-key-material',
        ),
      );
      final jumpHostId = await db
          .into(db.hosts)
          .insert(
            HostsCompanion.insert(
              label: 'Jump Host',
              hostname: '10.0.0.31',
              username: 'jump',
              keyId: Value(selectedJumpKeyId),
            ),
          );
      final hostId = await db
          .into(db.hosts)
          .insert(
            HostsCompanion.insert(
              label: 'Target Host',
              hostname: '10.0.0.32',
              username: 'target',
              jumpHostId: Value(jumpHostId),
            ),
          );

      await service.connectToHost(hostId);

      final config = service.capturedConfig;
      expect(config, isNotNull);
      expect(config!.jumpHost, isNotNull);
      expect(config.jumpHost!.privateKey, isNull);
      expect(config.jumpHost!.identityKeys, hasLength(2));
    });

    test('connectToHost skips Auto keys when host has a password', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final encryptionService = SecretEncryptionService.forTesting();
      final hostRepo = HostRepository(db, encryptionService);
      final keyRepo = KeyRepository(db, encryptionService);
      final service = _CapturingSshService(
        hostRepository: hostRepo,
        keyRepository: keyRepo,
      );

      await keyRepo.insert(
        SshKeysCompanion.insert(
          name: 'Unused Auto Key',
          keyType: 'ed25519',
          publicKey: 'ssh-ed25519 EEEE...',
          privateKey: 'unused-key-material',
        ),
      );
      final hostId = await hostRepo.insert(
        HostsCompanion.insert(
          label: 'Password Host',
          hostname: '10.0.0.12',
          username: 'admin',
          password: const Value('secret'),
        ),
      );

      await service.connectToHost(hostId);

      final config = service.capturedConfig;
      expect(config, isNotNull);
      expect(config!.password, 'secret');
      expect(config.identityKeys, isNull);
    });

    test(
      'Auto prefers hybrid keys before the cap, strict mode checks parsed keys',
      () async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final keys = KeyRepository(db, SecretEncryptionService.forTesting());
        final service = SshService(
          keyRepository: keys,
          knownHostsRepository: KnownHostsRepository(db),
          socketConnector: (_, _, {timeout}) =>
              fail('Must fail before opening a socket'),
        );
        for (var i = 0; i < 6; i++) {
          await keys.insert(
            SshKeysCompanion.insert(
              name: 'Key $i',
              keyType: i == 5 ? 'ssh-mldsa44-ed25519' : 'ssh-ed25519',
              publicKey: 'ignored',
              privateKey: sshEd25519PrivateKey,
            ),
          );
        }
        final config = await service.buildTestConnectionConfig(
          hostname: 'example.com',
          port: 22,
          username: 'test',
          password: 'unused',
          requirePostQuantum: true,
        );
        expect(config.password, isNull);
        expect(config.identityKeys, hasLength(5));
        expect(config.identityKeys!.first.name, 'Key 5');
        final result = await service.connect(config);
        expect(result.success, isFalse);
        expect(result.error, contains('login key'));
      },
    );

    test('buildTestConnectionConfig uses Auto keys capped at 5 when no key or password is set', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final encryptionService = SecretEncryptionService.forTesting();
      final hostRepo = HostRepository(db, encryptionService);
      final keyRepo = KeyRepository(db, encryptionService);
      final service = SshService(
        hostRepository: hostRepo,
        keyRepository: keyRepo,
      );

      for (var i = 0; i < 7; i++) {
        await keyRepo.insert(
          SshKeysCompanion.insert(
            name: 'Auto Key $i',
            keyType: 'ed25519',
            publicKey: 'ssh-ed25519 KEY$i',
            privateKey: 'key-material-$i',
          ),
        );
      }

      final config = await service.buildTestConnectionConfig(
        hostname: '10.0.0.40',
        port: 22,
        username: 'admin',
      );

      expect(config.password, isNull);
      expect(config.privateKey, isNull);
      expect(config.identityKeys, hasLength(5));
      expect(config.identityKeys!.map((key) => key.name).toList(), [
        'Auto Key 0',
        'Auto Key 1',
        'Auto Key 2',
        'Auto Key 3',
        'Auto Key 4',
      ]);
    });

    test(
      'buildTestConnectionConfig skips Auto keys when a password is set',
      () async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final encryptionService = SecretEncryptionService.forTesting();
        final hostRepo = HostRepository(db, encryptionService);
        final keyRepo = KeyRepository(db, encryptionService);
        final service = SshService(
          hostRepository: hostRepo,
          keyRepository: keyRepo,
        );

        await keyRepo.insert(
          SshKeysCompanion.insert(
            name: 'Unused Auto Key',
            keyType: 'ed25519',
            publicKey: 'ssh-ed25519 UNUSED',
            privateKey: 'unused-key-material',
          ),
        );

        final config = await service.buildTestConnectionConfig(
          hostname: '10.0.0.41',
          port: 22,
          username: 'admin',
          password: 'secret',
        );

        expect(config.password, 'secret');
        expect(config.privateKey, isNull);
        expect(config.identityKeys, isNull);
      },
    );

    test('buildTestConnectionConfig keeps explicit key override', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final encryptionService = SecretEncryptionService.forTesting();
      final hostRepo = HostRepository(db, encryptionService);
      final keyRepo = KeyRepository(db, encryptionService);
      final service = SshService(
        hostRepository: hostRepo,
        keyRepository: keyRepo,
      );

      final selectedKeyId = await keyRepo.insert(
        SshKeysCompanion.insert(
          name: 'Selected Key',
          keyType: 'ed25519',
          publicKey: 'ssh-ed25519 SELECTED',
          privateKey: 'selected-key-material',
          passphrase: const Value('key-pass'),
        ),
      );
      await keyRepo.insert(
        SshKeysCompanion.insert(
          name: 'Other Key',
          keyType: 'rsa',
          publicKey: 'ssh-rsa OTHER',
          privateKey: 'other-key-material',
        ),
      );

      final config = await service.buildTestConnectionConfig(
        hostname: '10.0.0.42',
        port: 2222,
        username: 'root',
        keyId: selectedKeyId,
      );

      expect(config.privateKey, 'selected-key-material');
      expect(config.passphrase, 'key-pass');
      expect(config.identityKeys, isNull);
    });

    test('buildTestConnectionConfig falls back to Auto keys when selected key is missing', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final encryptionService = SecretEncryptionService.forTesting();
      final hostRepo = HostRepository(db, encryptionService);
      final keyRepo = _CountingKeyRepository(
        db,
        encryptionService,
        returnNullOnGetById: true,
      );
      final service = SshService(
        hostRepository: hostRepo,
        keyRepository: keyRepo,
      );

      final selectedKeyId = await keyRepo.insert(
        SshKeysCompanion.insert(
          name: 'Missing Key',
          keyType: 'ed25519',
          publicKey: 'ssh-ed25519 MISSING',
          privateKey: 'missing-key-material',
        ),
      );
      await keyRepo.insert(
        SshKeysCompanion.insert(
          name: 'Auto Key',
          keyType: 'rsa',
          publicKey: 'ssh-rsa AUTO',
          privateKey: 'auto-key-material',
        ),
      );

      final config = await service.buildTestConnectionConfig(
        hostname: '10.0.0.43',
        port: 22,
        username: 'root',
        keyId: selectedKeyId,
      );

      expect(config.privateKey, isNull);
      expect(config.identityKeys, hasLength(2));
    });

    test('buildTestConnectionConfig throws FormatException for unreadable explicit key', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final encryptionService = SecretEncryptionService.forTesting();
      final hostRepo = HostRepository(db, encryptionService);
      final keyRepo = KeyRepository(db, encryptionService);
      final service = SshService(
        hostRepository: hostRepo,
        keyRepository: keyRepo,
      );

      final keyId = await db
          .into(db.sshKeys)
          .insert(
            SshKeysCompanion.insert(
              name: 'Unreadable Explicit Key',
              keyType: 'ed25519',
              publicKey: 'ssh-ed25519 BAD',
              privateKey: _structurallyValidInvalidEncryptedSecret(),
            ),
          );

      await expectLater(
        () => service.buildTestConnectionConfig(
          hostname: '10.0.0.44',
          port: 22,
          username: 'admin',
          keyId: keyId,
        ),
        throwsA(isA<FormatException>()),
      );
    });

    test(
      'buildTestConnectionConfig fetches Auto keys once for host and jump host',
      () async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final encryptionService = SecretEncryptionService.forTesting();
        final hostRepo = HostRepository(db, encryptionService);
        final keyRepo = _CountingKeyRepository(db, encryptionService);
        final service = SshService(
          hostRepository: hostRepo,
          keyRepository: keyRepo,
        );

        final jumpHostId = await db
            .into(db.hosts)
            .insert(
              HostsCompanion.insert(
                label: 'Jump Host',
                hostname: '10.0.0.45',
                username: 'jump',
              ),
            );
        await keyRepo.insert(
          SshKeysCompanion.insert(
            name: 'Auto Key 1',
            keyType: 'ed25519',
            publicKey: 'ssh-ed25519 AAAA',
            privateKey: 'key-material-1',
          ),
        );
        await keyRepo.insert(
          SshKeysCompanion.insert(
            name: 'Auto Key 2',
            keyType: 'rsa',
            publicKey: 'ssh-rsa BBBB',
            privateKey: 'key-material-2',
          ),
        );

        final config = await service.buildTestConnectionConfig(
          hostname: '10.0.0.46',
          port: 22,
          username: 'target',
          jumpHostId: jumpHostId,
        );

        expect(config.identityKeys, hasLength(2));
        expect(config.jumpHost, isNotNull);
        expect(config.jumpHost!.identityKeys, hasLength(2));
        expect(
          identical(config.identityKeys, config.jumpHost!.identityKeys),
          isTrue,
        );
        expect(keyRepo.getAllCallCount, 1);
      },
    );

    test(
      'buildTestConnectionConfig resolves jump host loop from edited host',
      () async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final encryptionService = SecretEncryptionService.forTesting();
        final hostRepo = HostRepository(db, encryptionService);
        final keyRepo = KeyRepository(db, encryptionService);
        final service = SshService(
          hostRepository: hostRepo,
          keyRepository: keyRepo,
        );

        final editedId = await db
            .into(db.hosts)
            .insert(
              HostsCompanion.insert(
                label: 'Edited',
                hostname: 'edited.example.com',
                username: 'user',
              ),
            );
        final jumpId = await db
            .into(db.hosts)
            .insert(
              HostsCompanion.insert(
                label: 'Jump',
                hostname: 'jump.example.com',
                username: 'jump',
                jumpHostId: Value(editedId),
              ),
            );

        final config = await service.buildTestConnectionConfig(
          hostname: 'edited.example.com',
          port: 22,
          username: 'user',
          jumpHostId: jumpId,
          fromHostId: editedId,
        );

        expect(config.jumpHost, isNotNull);
        expect(config.jumpHost!.hostname, 'jump.example.com');
        expect(config.jumpHost!.jumpHost, isNull);
      },
    );

    test('connect refuses without a host key store', () async {
      const config = SshConnectionConfig(
        hostname: 'example.invalid',
        port: 22,
        username: 'user',
        connectionTimeout: Duration(seconds: 2),
      );

      final result = await sshService.connect(config);

      expect(result.success, isFalse);
      expect(
        result.error,
        contains('SSH host key verification is unavailable'),
      );
    });

    for (final passphrase in <String?>[null, 'incorrect']) {
      test(
        'unusable encrypted identity ($passphrase) opens no sockets',
        () async {
          final db = AppDatabase.forTesting(NativeDatabase.memory());
          addTearDown(db.close);
          var socketCalls = 0;
          final service = SshService(
            knownHostsRepository: KnownHostsRepository(db),
            socketConnector: (host, port, {timeout}) async {
              socketCalls++;
              throw StateError('must parse before opening sockets');
            },
          );
          final result = await service.connect(
            SshConnectionConfig(
              hostname: 'destination',
              port: 22,
              username: 'test',
              privateKey: sshEd25519EncryptedPrivateKey,
              passphrase: passphrase,
              jumpHost: const SshConnectionConfig(
                hostname: 'jump',
                port: 22,
                username: 'test',
              ),
            ),
          );
          expect(result.success, isFalse);
          expect(result.error, contains('passphrase'));
          expect(socketCalls, 0);
        },
      );
    }

    test(
      'skips unusable auto identities and authenticates with a usable key',
      () async {
        final fixture = await _AuthenticationFixture.create(
          hostname: 'destination',
          keyBytes: [1, 2, 3],
        );
        SshKey identity(int id, String pem, String? passphrase) => SshKey(
          id: id,
          name: 'test',
          keyType: 'ssh-ed25519',
          publicKey: '',
          privateKey: pem,
          passphrase: passphrase,
          createdAt: DateTime(2026),
        );
        final result = await fixture.service.connect(
          SshConnectionConfig(
            hostname: 'destination',
            port: 22,
            username: 'test',
            identityKeys: [
              identity(1, 'invalid PEM', null),
              identity(2, sshEd25519EncryptedPrivateKey, null),
              identity(3, sshEd25519EncryptedPrivateKey, 'incorrect'),
              identity(4, sshEd25519EncryptedPrivateKey, 'correct'),
            ],
          ),
        );
        expect(result.success, isTrue);
        expect(fixture.capturedIdentities, hasLength(1));
        expect(
          fixture.capturedIdentities!.single.toPublicKey().encode(),
          SSHKeyPair.fromPem(sshEd25519PrivateKey).single
              .toPublicKey()
              .encode(),
        );
        await result.closeAll();
      },
    );

    test('reconnects without deriving a protected key again', () async {
      final parsedKeys = <(String, String?)>[];
      final fixture = await _AuthenticationFixture.create(
        hostname: 'destination',
        keyBytes: [1, 2, 3],
        connections: 3,
        identityCache: SshIdentityCache(
          parse: (keys) {
            parsedKeys.addAll(keys);
            return parseOpenSshPrivateKeys(keys);
          },
        ),
      );
      final key = SshKey(
        id: 1,
        name: 'test',
        keyType: 'ssh-ed25519',
        publicKey: '',
        privateKey: sshEd25519EncryptedPrivateKey,
        passphrase: sshKeyFixturePassphrase,
        createdAt: DateTime(2026),
      );
      final selected = SshConnectionConfig(
        hostname: 'destination',
        port: 22,
        username: 'test',
        privateKey: key.privateKey,
        passphrase: key.passphrase,
      );
      final automatic = SshConnectionConfig(
        hostname: 'destination',
        port: 22,
        username: 'test',
        identityKeys: [key],
      );

      final identities = <SSHKeyPair>{};
      for (final config in [selected, selected, automatic]) {
        final result = await fixture.service.connect(config);
        expect(result.success, isTrue);
        identities.add(fixture.capturedIdentities!.single);
        await result.closeAll();
      }
      expect(identities, hasLength(1));
      expect(parsedKeys, hasLength(1));
    });

    test('parses shared auto identities once for host and jump host', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final repository = KnownHostsRepository(db);
      final hostKey = _ed25519HostKeyBlob([1, 2, 3]);
      for (final hostname in ['destination', 'jump']) {
        await _seedTrustedHost(
          repository,
          hostname: hostname,
          hostKeyBytes: hostKey,
        );
      }
      final endpoint = _FakeForwardHostKeySocket(hostKey);
      final identityLists = <List<SSHKeyPair>?>[];
      final service = SshService(
        knownHostsRepository: repository,
        socketConnector: (host, port, {timeout}) async =>
            _FakeHostKeySocket(hostKey),
        clientFactory:
            (
              socket, {
              required username,
              onVerifyHostKey,
              onPasswordRequest,
              onUserInfoRequest,
              identities,
              keepAliveInterval,
              requirePostQuantum = false,
            }) {
              identityLists.add(identities);
              final client = MockSshClient();
              when(client.close).thenAnswer((_) async {});
              when(() => client.forwardLocal('destination', 22))
                  .thenAnswer((_) async => endpoint);
              when(() => client.authenticated).thenAnswer((_) async {
                final bytes = await (socket as HostKeySource).hostKeyBytes;
                await onVerifyHostKey!(
                  'ssh-ed25519',
                  _hostKeyCallbackFingerprint(bytes),
                );
              });
              return client;
            },
      );
      final identityKeys = [
        SshKey(
          id: 1,
          name: 'auto',
          keyType: 'ssh-ed25519',
          publicKey: '',
          privateKey: sshEd25519PrivateKey,
          createdAt: DateTime(2026),
        ),
      ];

      final result = await service.connect(
        SshConnectionConfig(
          hostname: 'destination',
          port: 22,
          username: 'test',
          identityKeys: identityKeys,
          jumpHost: SshConnectionConfig(
            hostname: 'jump',
            port: 22,
            username: 'test',
            identityKeys: identityKeys,
          ),
        ),
      );

      expect(result.success, isTrue);
      expect(identityLists, hasLength(2));
      expect(identityLists.first, hasLength(1));
      expect(identical(identityLists.first, identityLists.last), isTrue);
      await result.closeAll();
    });

    for (final phase in ['trusted', 'untrusted', 'probe', 'jump']) {
      test(
        'client factory failure cleans acquired resources during $phase',
        () async {
          final db = AppDatabase.forTesting(NativeDatabase.memory());
          addTearDown(db.close);
          final repository = KnownHostsRepository(db);
          final hostKey = _ed25519HostKeyBlob([1, 2, 3]);
          if (phase == 'trusted' || phase == 'jump') {
            await _seedTrustedHost(
              repository,
              hostname: 'destination',
              hostKeyBytes: hostKey,
            );
          }
          if (phase == 'jump') {
            await _seedTrustedHost(
              repository,
              hostname: 'jump',
              hostKeyBytes: hostKey,
            );
          }
          final endpoint = _FakeForwardHostKeySocket(hostKey);
          final jump = MockSshClient();
          when(() => jump.authenticated).thenAnswer((_) async {});
          when(jump.close).thenAnswer((_) async {});
          when(() => jump.forwardLocal('destination', 22))
              .thenAnswer((_) async => endpoint);
          final failure = StateError('client construction failed');
          final service = SshService(
            knownHostsRepository: repository,
            hostKeyPromptHandler: (_) async => HostKeyTrustDecision.trust,
            socketConnector: (host, port, {timeout}) async => host == 'jump'
                ? _FakeHostKeySocket(hostKey)
                : phase == 'probe'
                ? _DestroyTrackingSocket(endpoint)
                : endpoint,
            clientFactory:
                (
                  socket, {
                  required username,
                  onVerifyHostKey,
                  onPasswordRequest,
                  onUserInfoRequest,
                  identities,
                  keepAliveInterval,
                  requirePostQuantum = false,
                }) {
                  if (phase == 'jump' && !identical(socket, endpoint)) {
                    return jump;
                  }
                  throw failure;
                },
          );
          await expectLater(
            service.connect(
              SshConnectionConfig(
                hostname: 'destination',
                port: 22,
                username: 'test',
                jumpHost: phase == 'jump'
                    ? const SshConnectionConfig(
                        hostname: 'jump',
                        port: 22,
                        username: 'test',
                      )
                    : null,
              ),
            ),
            throwsA(same(failure)),
          );
          if (phase == 'probe') {
            expect(endpoint.closeCalls, 1);
          } else {
            expect(endpoint.destroyed, isTrue);
          }
          if (phase == 'jump') verify(jump.close).called(1);
        },
      );
    }

    test(
      'connect prompts for unknown host before auth client creation',
      () async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final knownHostsRepository = KnownHostsRepository(db);
        final hostKeyBytes = _ed25519HostKeyBlob([1, 2, 3]);
        final sockets = [
          _FakeHostKeySocket(hostKeyBytes),
          _FakeHostKeySocket(hostKeyBytes),
        ];
        final client = MockSshClient();
        var socketIndex = 0;
        var promptCount = 0;
        var clientFactoryCalls = 0;

        when(client.close).thenAnswer((_) async {});

        final service = SshService(
          knownHostsRepository: knownHostsRepository,
          hostKeyPromptHandler: (request) async {
            promptCount++;
            expect(request.isReplacement, isFalse);
            expect(clientFactoryCalls, 0);
            return HostKeyTrustDecision.trust;
          },
          socketConnector: (host, port, {timeout}) async {
            expect(host, 'new.example.com');
            expect(port, 22);
            return sockets[socketIndex++];
          },
          clientFactory:
              (
                socket, {
                required username,
                onVerifyHostKey,
                onPasswordRequest,
                onUserInfoRequest,
                identities,
                keepAliveInterval,
                requirePostQuantum = false,
              }) {
                clientFactoryCalls++;
                when(() => client.authenticated).thenAnswer((_) async {
                  final bytes = await (socket as HostKeySource).hostKeyBytes;
                  final trusted = await onVerifyHostKey!(
                    'ssh-ed25519',
                    _hostKeyCallbackFingerprint(bytes),
                  );
                  expect(trusted, isTrue);
                });
                return client;
              },
        );

        const config = SshConnectionConfig(
          hostname: 'new.example.com',
          port: 22,
          username: 'tester',
        );

        final result = await service.connect(config);

        expect(result.success, isTrue);
        expect(socketIndex, 2);
        expect(promptCount, 1);
        expect(clientFactoryCalls, 1);
        expect(
          await knownHostsRepository.getByHost('new.example.com', 22),
          isNotNull,
        );
      },
    );

    test('connect rejects unknown host without starting auth', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final knownHostsRepository = KnownHostsRepository(db);
      final socket = _FakeHostKeySocket(_ed25519HostKeyBlob([1, 2, 3]));
      var clientFactoryCalls = 0;

      final service = SshService(
        knownHostsRepository: knownHostsRepository,
        hostKeyPromptHandler: (_) async => HostKeyTrustDecision.reject,
        socketConnector: (host, port, {timeout}) async => socket,
        clientFactory:
            (
              socket, {
              required username,
              onVerifyHostKey,
              onPasswordRequest,
              onUserInfoRequest,
              identities,
              keepAliveInterval,
              requirePostQuantum = false,
            }) {
              clientFactoryCalls++;
              return MockSshClient();
            },
      );

      const config = SshConnectionConfig(
        hostname: 'reject.example.com',
        port: 22,
        username: 'tester',
      );

      final result = await service.connect(config);

      expect(result.success, isFalse);
      expect(result.error, contains('not trusted yet'));
      expect(clientFactoryCalls, 0);
      expect(
        await knownHostsRepository.getByHost('reject.example.com', 22),
        isNull,
      );
    });

    test('connect accepts pretrusted host without prompting', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final knownHostsRepository = KnownHostsRepository(db);
      final hostKeyBytes = _ed25519HostKeyBlob([4, 5, 6]);
      final trustedHostKey = VerifiedHostKey(
        hostname: 'trusted.example.com',
        port: 22,
        keyType: 'ssh-ed25519',
        hostKeyBytes: hostKeyBytes,
      );
      await knownHostsRepository.upsertTrustedHost(
        hostname: trustedHostKey.hostname,
        port: trustedHostKey.port,
        keyType: trustedHostKey.trustedKeyType,
        fingerprint: trustedHostKey.fingerprint,
        encodedHostKey: trustedHostKey.encodedHostKey,
        resetFirstSeen: true,
      );
      final sockets = [_FakeHostKeySocket(hostKeyBytes)];
      final client = MockSshClient();
      var socketIndex = 0;
      var promptCount = 0;
      var clientFactoryCalls = 0;

      when(client.close).thenAnswer((_) async {});

      final service = SshService(
        knownHostsRepository: knownHostsRepository,
        hostKeyPromptHandler: (_) async {
          promptCount++;
          return HostKeyTrustDecision.reject;
        },
        socketConnector: (host, port, {timeout}) async =>
            sockets[socketIndex++],
        clientFactory:
            (
              socket, {
              required username,
              onVerifyHostKey,
              onPasswordRequest,
              onUserInfoRequest,
              identities,
              keepAliveInterval,
              requirePostQuantum = false,
            }) {
              clientFactoryCalls++;
              when(() => client.authenticated).thenAnswer((_) async {
                final bytes = await (socket as HostKeySource).hostKeyBytes;
                final trusted = await onVerifyHostKey!(
                  'ssh-ed25519',
                  _hostKeyCallbackFingerprint(bytes),
                );
                expect(trusted, isTrue);
              });
              return client;
            },
      );

      const config = SshConnectionConfig(
        hostname: 'trusted.example.com',
        port: 22,
        username: 'tester',
      );

      final result = await service.connect(config);

      expect(result.success, isTrue);
      expect(socketIndex, 1);
      expect(clientFactoryCalls, 1);
      expect(promptCount, 0);
    });

    test('connect prompts interactively when host has no password', () async {
      SshAuthChallenge? seenChallenge;

      final fixture = await _AuthenticationFixture.create(
        hostname: 'prompt.example.com',
        keyBytes: [9, 9, 9],
        promptHandler: (challenge) async {
          seenChallenge = challenge;
          return ['typed-secret'];
        },
      );

      const config = SshConnectionConfig(
        hostname: 'prompt.example.com',
        port: 22,
        username: 'tester',
      );

      final result = await fixture.service.connect(config);

      expect(result.success, isTrue);
      // Password auth is enabled and answered by the interactive prompt.
      expect(fixture.capturedPassword, isNotNull);
      expect(await fixture.capturedPassword!(), 'typed-secret');
      expect(seenChallenge, isNotNull);
      expect(seenChallenge!.hostLabel, 'tester@prompt.example.com:22');
      expect(seenChallenge!.prompts, hasLength(1));
      expect(seenChallenge!.prompts.single.echo, isFalse);
      // Keyboard-interactive is also enabled so PAM logins can be answered.
      expect(fixture.capturedUserInfo, isNotNull);
    });

    test('connect uses stored password without prompting', () async {
      var promptCalls = 0;

      final fixture = await _AuthenticationFixture.create(
        hostname: 'stored.example.com',
        keyBytes: [8, 8, 8],
        promptHandler: (challenge) async {
          promptCalls++;
          return null;
        },
      );

      const config = SshConnectionConfig(
        hostname: 'stored.example.com',
        port: 22,
        username: 'tester',
        password: 'stored-pass',
      );

      final result = await fixture.service.connect(config);

      expect(result.success, isTrue);
      expect(fixture.capturedPassword, isNotNull);
      expect(await fixture.capturedPassword!(), 'stored-pass');
      // A single hidden keyboard-interactive prompt reuses the stored
      // password instead of prompting the user.
      expect(fixture.capturedUserInfo, isNotNull);
      expect(
        await fixture.capturedUserInfo!(
          SSHUserInfoRequest('', '', [SSHUserInfoPrompt('Password:', false)]),
        ),
        ['stored-pass'],
      );
      expect(promptCalls, 0);
    });

    test(
      'connect leaves password auth disabled without a prompt handler',
      () async {
        final fixture = await _AuthenticationFixture.create(
          hostname: 'nohandler.example.com',
          keyBytes: [7, 7, 7],
        );

        const config = SshConnectionConfig(
          hostname: 'nohandler.example.com',
          port: 22,
          username: 'tester',
        );

        final result = await fixture.service.connect(config);

        expect(result.success, isTrue);
        expect(fixture.capturedPassword, isNull);
        expect(fixture.capturedUserInfo, isNull);
      },
    );

    for (final keyboard in [true, false]) {
      test(
        'cancelled authentication ignores a late response, keyboard-interactive $keyboard',
        () async {
          final token = SshConnectionCancellationToken();
          final response = Completer<List<String>?>();
          final shown = Completer<SshAuthChallenge>();
          final fixture = await _AuthenticationFixture.create(
            hostname: 'demo.example.org',
            keyBytes: [2, 4, 6],
            promptHandler: (challenge) {
              shown.complete(challenge);
              return response.future;
            },
          );
          const config = SshConnectionConfig(
            hostname: 'demo.example.org',
            port: 22,
            username: 'demo',
          );
          final result = await fixture.service.connect(
            config,
            cancellationToken: token,
          );
          expect(result.success, isTrue);
          final answer = Future<Object?>.sync(
            () => keyboard
                ? fixture.capturedUserInfo!(
                    SSHUserInfoRequest('Sign in', '', [
                      SSHUserInfoPrompt('Code', false),
                    ]),
                  )
                : fixture.capturedPassword!(),
          );
          expect((await shown.future).cancellation, same(token.cancelled));
          token.cancel();
          response.complete(['synthetic']);
          expect(await answer, isNull);
        },
      );
    }

    test(
      'connect maps keyboard-interactive prompts to the interactive handler',
      () async {
        SshAuthChallenge? seenChallenge;

        final fixture = await _AuthenticationFixture.create(
          hostname: 'kbi.example.com',
          keyBytes: [6, 6, 6],
          promptHandler: (challenge) async {
            seenChallenge = challenge;
            return ['otp-123', 'kbi-pass'];
          },
        );

        const config = SshConnectionConfig(
          hostname: 'kbi.example.com',
          port: 22,
          username: 'tester',
        );

        final result = await fixture.service.connect(config);

        expect(result.success, isTrue);
        expect(fixture.capturedUserInfo, isNotNull);
        final responses = await fixture.capturedUserInfo!(
          SSHUserInfoRequest('Two-factor', 'Enter your codes', [
            SSHUserInfoPrompt('Token:', true),
            SSHUserInfoPrompt('Password:', false),
          ]),
        );
        expect(responses, ['otp-123', 'kbi-pass']);
        expect(seenChallenge, isNotNull);
        expect(seenChallenge!.name, 'Two-factor');
        expect(seenChallenge!.instruction, 'Enter your codes');
        expect(seenChallenge!.prompts, hasLength(2));
        expect(seenChallenge!.prompts[0].prompt, 'Token:');
        expect(seenChallenge!.prompts[0].echo, isTrue);
        expect(seenChallenge!.prompts[1].prompt, 'Password:');
        expect(seenChallenge!.prompts[1].echo, isFalse);
      },
    );

    test(
      'connect only reuses the stored password for a real password prompt',
      () async {
        var promptCalls = 0;

        final fixture = await _AuthenticationFixture.create(
          hostname: 'pam.example.com',
          keyBytes: [5, 5, 5],
          promptHandler: (challenge) async {
            promptCalls++;
            return ['user-entered'];
          },
        );

        const config = SshConnectionConfig(
          hostname: 'pam.example.com',
          port: 22,
          username: 'tester',
          password: 'stored-pass',
        );

        final result = await fixture.service.connect(config);
        expect(result.success, isTrue);
        expect(fixture.capturedUserInfo, isNotNull);

        // A plain password prompt reuses the stored password without prompting.
        expect(
          await fixture.capturedUserInfo!(
            SSHUserInfoRequest('', '', [SSHUserInfoPrompt('Password:', false)]),
          ),
          ['stored-pass'],
        );
        expect(promptCalls, 0);

        // A one-time-code prompt must reach the user, not receive the password.
        expect(
          await fixture.capturedUserInfo!(
            SSHUserInfoRequest('', '', [
              SSHUserInfoPrompt('Verification code:', false),
            ]),
          ),
          ['user-entered'],
        );
        expect(promptCalls, 1);

        // A forced password-change prompt must also reach the user.
        expect(
          await fixture.capturedUserInfo!(
            SSHUserInfoRequest('', 'You are required to change your password', [
              SSHUserInfoPrompt('New password:', false),
            ]),
          ),
          ['user-entered'],
        );
        expect(promptCalls, 2);
      },
    );

    test(
      'connect answers a zero-prompt keyboard-interactive request emptily',
      () async {
        var promptCalls = 0;

        final fixture = await _AuthenticationFixture.create(
          hostname: 'banner.example.com',
          keyBytes: [4, 4, 4],
          promptHandler: (challenge) async {
            promptCalls++;
            return null;
          },
        );

        const config = SshConnectionConfig(
          hostname: 'banner.example.com',
          port: 22,
          username: 'tester',
        );

        final result = await fixture.service.connect(config);
        expect(result.success, isTrue);
        expect(fixture.capturedUserInfo, isNotNull);

        // An informational (zero-prompt) request is answered with no responses
        // and must not surface an empty credential dialog.
        expect(
          await fixture.capturedUserInfo!(
            SSHUserInfoRequest('Notice', 'Welcome to the server', const []),
          ),
          isEmpty,
        );
        expect(promptCalls, 0);
      },
    );

    for (final (label, reason) in <(String, SSHError?)>[
      ('closes the stream', null),
      ('resets the socket', SSHSocketError(const SocketException('reset'))),
    ]) {
      test('reconnects with the typed password when the server $label '
          'while checking it', () async {
        final challenges = <SshAuthChallenge>[];
        final sentPasswords = <String?>[];
        final fixture = await _ReconnectFixture.create(
          promptHandler: (challenge) async {
            challenges.add(challenge);
            return ['typed-secret'];
          },
          steps: [
            (onPassword, _) async {
              sentPasswords.add(await onPassword!());
              return Future<void>.error(
                SSHAuthAbortError(
                  'Connection closed before authentication',
                  reason,
                ),
              );
            },
            (onPassword, _) async {
              sentPasswords.add(await onPassword!());
            },
          ],
        );

        final result = await fixture.service.connect(_ReconnectFixture.config);

        expect(result.success, isTrue);
        expect(fixture.socketCount, 2);
        expect(sentPasswords, ['typed-secret', 'typed-secret']);
        expect(challenges, hasLength(1));
        verify(fixture.clients.first.close).called(1);
        verifyNever(fixture.clients.last.close);
      });
    }

    test(
      'offers the typed password to the reconnect once, then asks again',
      () async {
        var promptCalls = 0;
        final sentAnswers = <Object?>[];
        final fixture = await _ReconnectFixture.create(
          promptHandler: (challenge) async {
            promptCalls++;
            return ['answer-$promptCalls'];
          },
          steps: [
            (onPassword, _) async {
              sentAnswers.add(await onPassword!());
              return Future<void>.error(
                SSHAuthAbortError('Connection closed before authentication'),
              );
            },
            (onPassword, onUserInfo) async {
              sentAnswers
                ..add(await onPassword!())
                // The server turned the replayed password down.
                ..add(
                  await onUserInfo!(
                    SSHUserInfoRequest('', '', [
                      SSHUserInfoPrompt('Password:', false),
                    ]),
                  ),
                );
            },
          ],
        );

        final result = await fixture.service.connect(_ReconnectFixture.config);

        expect(result.success, isTrue);
        expect(sentAnswers, [
          'answer-1',
          'answer-1',
          ['answer-2'],
        ]);
        expect(promptCalls, 2);
      },
    );

    test('reconnects with a password typed after the server dropped the '
        'connection', () async {
      final prompted = Completer<void>();
      final answer = Completer<List<String>?>();
      final sentPasswords = <String?>[];
      final fixture = await _ReconnectFixture.create(
        promptHandler: (challenge) {
          prompted.complete();
          return answer.future;
        },
        steps: [
          (onPassword, _) async {
            // LoginGraceTime runs out while the dialog is still open.
            unawaited(Future.sync(onPassword!));
            await prompted.future;
            return Future<void>.error(
              SSHAuthAbortError('Connection closed before authentication'),
            );
          },
          (onPassword, _) async {
            sentPasswords.add(await onPassword!());
          },
        ],
      );

      final connecting = fixture.service.connect(_ReconnectFixture.config);
      await prompted.future;
      await pumpEventQueue();
      expect(fixture.socketCount, 1);

      answer.complete(['late-secret']);
      final result = await connecting;

      expect(result.success, isTrue);
      expect(fixture.socketCount, 2);
      expect(sentPasswords, ['late-secret']);
    });

    for (final (label, reason, unreachable) in [
      ('the connection drops', null, true),
      ('the socket fails', SSHSocketError('reset'), true),
      (
        'the server gives a reason',
        SSHDisconnectError(2, 'Too many authentication failures'),
        false,
      ),
      ('the host key is rejected', SSHHostkeyError('Mismatch'), false),
    ]) {
      test(
        'while signing in, unreachable is $unreachable when $label',
        () async {
          Future<void> fail(
            SSHPasswordRequestHandler? _,
            SSHUserInfoRequestHandler? _,
          ) => Future<void>.error(
            SSHAuthAbortError(
              'Connection closed before authentication',
              reason,
            ),
          );
          final fixture = await _ReconnectFixture.create(steps: [fail, fail]);
          final result = await fixture.service.connect(
            const SshConnectionConfig(
              hostname: 'reconnect.example.com',
              port: 22,
              username: 'tester',
              password: 'stored-pass',
            ),
          );
          expect(result.success, isFalse);
          expect(result.unreachable, unreachable);
        },
      );
    }

    test('reconnects a host with a stored password', () async {
      final sentPasswords = <String?>[];
      final fixture = await _ReconnectFixture.create(
        steps: [
          (onPassword, _) async {
            sentPasswords.add(await onPassword!());
            return Future<void>.error(
              SSHAuthAbortError('Connection closed before authentication'),
            );
          },
          (onPassword, _) async {
            sentPasswords.add(await onPassword!());
          },
        ],
      );

      final result = await fixture.service.connect(
        const SshConnectionConfig(
          hostname: 'reconnect.example.com',
          port: 22,
          username: 'tester',
          password: 'stored-pass',
        ),
      );

      expect(result.success, isTrue);
      expect(sentPasswords, ['stored-pass', 'stored-pass']);
    });

    for (final (label, answer, step)
        in <(String, List<String>?, _ServerAuthStep)>[
          (
            'the server disconnects with a reason',
            ['typed-secret'],
            (onPassword, _) async {
              await onPassword!();
              return Future<void>.error(
                SSHAuthAbortError(
                  'Connection closed before authentication',
                  SSHDisconnectError(2, 'Too many authentication failures'),
                ),
              );
            },
          ),
          (
            'the host key is rejected',
            ['typed-secret'],
            (onPassword, _) async {
              await onPassword!();
              return Future<void>.error(
                SSHAuthAbortError(
                  'Connection closed before authentication',
                  SSHHostkeyError('Hostkey verification failed'),
                ),
              );
            },
          ),
          (
            'nothing was asked',
            ['typed-secret'],
            (_, _) => Future<void>.error(
              SSHAuthAbortError('Connection closed before authentication'),
            ),
          ),
          (
            'the user declined the prompt',
            null,
            (onPassword, _) async {
              expect(await onPassword!(), isNull);
              return Future<void>.error(
                SSHAuthAbortError('Connection closed before authentication'),
              );
            },
          ),
        ]) {
      test('does not reconnect when $label', () async {
        final fixture = await _ReconnectFixture.create(
          promptHandler: (challenge) async => answer,
          steps: [step],
        );

        final result = await fixture.service.connect(_ReconnectFixture.config);

        expect(result.success, isFalse);
        expect(fixture.socketCount, 1);
      });
    }

    test('keeps trying to reach a server that restarts after the '
        'password', () async {
      final progress = <String>[];
      final fixture = await _ReconnectFixture.create(
        promptHandler: (challenge) async => ['typed-secret'],
        // A Mac unlocked over SSH restarts sshd, refusing connections
        // until it is back.
        refusedSockets: {2, 3},
        reconnectWindow: const Duration(seconds: 10),
        steps: [
          (onPassword, _) async {
            await onPassword!();
            return Future<void>.error(
              SSHAuthAbortError('Connection closed before authentication'),
            );
          },
          (_, _) async {},
        ],
      );

      final result = await fixture.service.connect(
        _ReconnectFixture.config,
        onProgress: (update) => progress.add(update.message),
      );

      expect(result.success, isTrue);
      expect(fixture.socketCount, 4);
      expect(fixture.clients, hasLength(2));
      expect(progress, contains('Waiting for the server to come back…'));
      // The first connection gets the 30 s default; reconnect attempts get
      // only what is left of the window.
      expect(fixture.socketTimeouts.first, const Duration(seconds: 30));
      expect(
        fixture.socketTimeouts.skip(1),
        everyElement(
          allOf(
            greaterThan(Duration.zero),
            lessThanOrEqualTo(const Duration(seconds: 10)),
          ),
        ),
      );
    });

    test('stops trying to reach the server when the window runs out', () async {
      final fixture = await _ReconnectFixture.create(
        promptHandler: (challenge) async => ['typed-secret'],
        refusedSockets: {2, 3},
        // No time left for another attempt after the pause.
        reconnectWindow: const Duration(seconds: 1),
        retryDelay: const Duration(seconds: 2),
        steps: [
          (onPassword, _) async {
            await onPassword!();
            return Future<void>.error(
              SSHAuthAbortError('Connection closed before authentication'),
            );
          },
        ],
      );

      final result = await fixture.service.connect(_ReconnectFixture.config);

      expect(result.success, isFalse);
      expect(fixture.socketCount, 2);
    });

    test('gives up on a tunnel that does not open within the window and '
        'closes it when it opens late', () async {
      final lateTunnel = Completer<SSHForwardChannel>();
      final lateSocket = _FakeForwardHostKeySocket(
        _JumpReconnectFixture.targetKey,
      );
      final fixture = await _JumpReconnectFixture.create(
        forward: (count) => count == 1
            ? Future.value(
                _FakeForwardHostKeySocket(_JumpReconnectFixture.targetKey),
              )
            : lateTunnel.future,
      );

      final result = await fixture.connect();

      expect(result.success, isFalse);
      expect(fixture.forwardCount, 2);
      lateTunnel.complete(lateSocket);
      await pumpEventQueue();
      expect(lateSocket.destroyed, isTrue);
    });

    test('does not reconnect through a jump connection that dropped', () async {
      final fixture = await _JumpReconnectFixture.create(
        forward: (_) => Future.value(
          _FakeForwardHostKeySocket(_JumpReconnectFixture.targetKey),
        ),
      );
      when(() => fixture.jumpClient.isClosed).thenReturn(true);

      final result = await fixture.connect();

      expect(result.success, isFalse);
      expect(fixture.forwardCount, 1);
    });

    test('does not offer a typed passphrase as the password', () async {
      var promptCalls = 0;
      final sentAnswers = <Object?>[];
      final fixture = await _ReconnectFixture.create(
        promptHandler: (challenge) async {
          promptCalls++;
          return ['answer-$promptCalls'];
        },
        steps: [
          (_, onUserInfo) async {
            sentAnswers.add(
              await onUserInfo!(
                SSHUserInfoRequest('', '', [
                  SSHUserInfoPrompt('Passphrase for key:', false),
                ]),
              ),
            );
            return Future<void>.error(
              SSHAuthAbortError('Connection closed before authentication'),
            );
          },
          (onPassword, _) async {
            sentAnswers.add(await onPassword!());
          },
        ],
      );

      final result = await fixture.service.connect(_ReconnectFixture.config);

      expect(result.success, isTrue);
      expect(sentAnswers, [
        ['answer-1'],
        'answer-2',
      ]);
      expect(promptCalls, 2);
    });

    test('reconnects only once', () async {
      var promptCalls = 0;
      Future<void> answerThenDrop(
        SSHPasswordRequestHandler? onPassword,
        SSHUserInfoRequestHandler? _,
      ) async {
        await onPassword!();
        return Future<void>.error(
          SSHAuthAbortError('Connection closed before authentication'),
        );
      }

      final fixture = await _ReconnectFixture.create(
        promptHandler: (challenge) async {
          promptCalls++;
          return ['typed-secret'];
        },
        steps: [answerThenDrop, answerThenDrop],
      );

      final result = await fixture.service.connect(_ReconnectFixture.config);

      expect(result.success, isFalse);
      expect(fixture.socketCount, 2);
      expect(promptCalls, 1);
    });

    test('reconnects with the typed password when authentication times out '
        'after answering', () async {
      final challenges = <SshAuthChallenge>[];
      final sentPasswords = <String?>[];
      final progress = <String>[];
      final fixture = await _ReconnectFixture.create(
        promptHandler: (challenge) async {
          challenges.add(challenge);
          return ['typed-secret'];
        },
        steps: [
          (onPassword, _) async {
            sentPasswords.add(await onPassword!());
            return Completer<void>().future;
          },
          (onPassword, _) async {
            sentPasswords.add(await onPassword!());
          },
        ],
      );

      final result = await fixture.service.connect(
        _ReconnectFixture.shortTimeoutConfig,
        onProgress: (update) => progress.add(update.message),
      );

      expect(result.success, isTrue);
      expect(fixture.socketCount, 2);
      expect(fixture.sockets.first.destroyed, isTrue);
      expect(fixture.sockets.last.destroyed, isFalse);
      expect(sentPasswords, ['typed-secret', 'typed-secret']);
      expect(challenges, hasLength(1));
      expect(progress, contains('Authentication timed out. Reconnecting…'));
      verify(fixture.clients.first.close).called(1);
      verifyNever(fixture.clients.last.close);
    });

    test('reconnects after a silent authentication timeout when the server '
        'later accepts without a prompt', () async {
      var promptCalls = 0;
      final fixture = await _ReconnectFixture.create(
        promptHandler: (_) async {
          promptCalls++;
          return ['unlock-secret'];
        },
        refusedSockets: {2},
        reconnectWindow: const Duration(seconds: 5),
        steps: [
          (onPassword, _) async {
            await onPassword!();
            // The server restarts without closing the connection.
            return Completer<void>().future;
          },
          (_, _) async {},
        ],
      );

      final result = await fixture.service.connect(
        _ReconnectFixture.shortTimeoutConfig,
      );

      expect(result.success, isTrue);
      expect(fixture.socketCount, 3);
      expect(fixture.clients, hasLength(2));
      expect(fixture.sockets.first.destroyed, isTrue);
      verify(fixture.clients.first.close).called(1);
      expect(promptCalls, 1);
    });

    test('reconnects after a timeout and again when the retry drops during '
        'unlock', () async {
      var promptCalls = 0;
      final sentPasswords = <String?>[];
      final fixture = await _ReconnectFixture.create(
        promptHandler: (_) async {
          promptCalls++;
          return ['typed-secret'];
        },
        steps: [
          // Attempt 1 stalls while the Mac sleeps during password entry.
          (onPassword, _) async {
            sentPasswords.add(await onPassword!());
            return Completer<void>().future;
          },
          // Attempt 2 replays the password, unlocks FileVault, and drops.
          (onPassword, _) async {
            sentPasswords.add(await onPassword!());
            return Future<void>.error(
              SSHAuthAbortError('Connection closed before authentication'),
            );
          },
          // Attempt 3 signs in with the saved key once macOS finishes booting.
          (_, _) async {},
        ],
      );

      final result = await fixture.service.connect(
        _ReconnectFixture.shortTimeoutConfig,
      );

      expect(result.success, isTrue);
      expect(fixture.socketCount, 3);
      expect(fixture.sockets.map((socket) => socket.destroyed), [
        true,
        false,
        false,
      ]);
      verify(fixture.clients[0].close).called(1);
      verify(fixture.clients[1].close).called(1);
      verifyNever(fixture.clients[2].close);
      expect(promptCalls, 1);
      expect(sentPasswords, ['typed-secret', 'typed-secret']);
    });

    test('reconnects after a drop and again when the retry times out '
        'silently', () async {
      var promptCalls = 0;
      final sentPasswords = <String?>[];
      final fixture = await _ReconnectFixture.create(
        promptHandler: (_) async {
          promptCalls++;
          return ['typed-secret'];
        },
        steps: [
          (onPassword, _) async {
            sentPasswords.add(await onPassword!());
            return Future<void>.error(
              SSHAuthAbortError('Connection closed before authentication'),
            );
          },
          (onPassword, _) async {
            sentPasswords.add(await onPassword!());
            return Completer<void>().future;
          },
          (_, _) async {},
        ],
      );

      final result = await fixture.service.connect(
        _ReconnectFixture.shortTimeoutConfig,
      );

      expect(result.success, isTrue);
      expect(fixture.socketCount, 3);
      expect(fixture.sockets.map((socket) => socket.destroyed), [
        false,
        true,
        false,
      ]);
      verify(fixture.clients[0].close).called(1);
      verify(fixture.clients[1].close).called(1);
      verifyNever(fixture.clients[2].close);
      expect(promptCalls, 1);
      expect(sentPasswords, ['typed-secret', 'typed-secret']);
    });

    test('reconnects a host with a stored password when authentication times '
        'out', () async {
      final sentPasswords = <String?>[];
      final fixture = await _ReconnectFixture.create(
        steps: [
          (onPassword, _) async {
            sentPasswords.add(await onPassword!());
            return Completer<void>().future;
          },
          (onPassword, _) async {
            sentPasswords.add(await onPassword!());
          },
        ],
      );

      final result = await fixture.service.connect(
        const SshConnectionConfig(
          hostname: 'reconnect.example.com',
          port: 22,
          username: 'tester',
          password: 'stored-pass',
          connectionTimeout: Duration(milliseconds: 40),
        ),
      );

      expect(result.success, isTrue);
      expect(fixture.socketCount, 2);
      expect(fixture.sockets.first.destroyed, isTrue);
      verify(fixture.clients.first.close).called(1);
      expect(sentPasswords, ['stored-pass', 'stored-pass']);
    });

    for (final (label, answer, step)
        in <(String, List<String>?, _ServerAuthStep)>[
          (
            'nothing was asked',
            ['typed-secret'],
            (_, _) => Completer<void>().future,
          ),
          (
            'the user declined the prompt',
            null,
            (onPassword, _) async {
              expect(await onPassword!(), isNull);
              return Completer<void>().future;
            },
          ),
        ]) {
      test('does not reconnect on timeout when $label', () async {
        final fixture = await _ReconnectFixture.create(
          promptHandler: (_) async => answer,
          steps: [step],
        );

        final result = await fixture.service.connect(
          _ReconnectFixture.shortTimeoutConfig,
        );

        expect(result.success, isFalse);
        expect(result.error, 'Authentication timed out');
        expect(fixture.socketCount, 1);
        expect(fixture.sockets.first.destroyed, isTrue);
      });
    }

    test('does not reconnect on timeout through a jump connection that '
        'dropped', () async {
      final fixture = await _JumpReconnectFixture.create(
        hangTargetAuth: true,
        forward: (_) => Future.value(
          _FakeForwardHostKeySocket(_JumpReconnectFixture.targetKey),
        ),
      );
      when(() => fixture.jumpClient.isClosed).thenReturn(true);

      final result = await fixture.connect(
        connectionTimeout: const Duration(milliseconds: 40),
      );

      expect(result.success, isFalse);
      expect(result.error, 'Authentication timed out');
      expect(fixture.forwardCount, 1);
    });

    test('reconnects only once on repeated authentication timeouts', () async {
      var promptCalls = 0;
      Future<void> answerThenHang(
        SSHPasswordRequestHandler? onPassword,
        SSHUserInfoRequestHandler? _,
      ) async {
        await onPassword!();
        return Completer<void>().future;
      }

      final fixture = await _ReconnectFixture.create(
        promptHandler: (_) async {
          promptCalls++;
          return ['typed-secret'];
        },
        steps: [answerThenHang, answerThenHang],
      );

      final result = await fixture.service.connect(
        _ReconnectFixture.shortTimeoutConfig,
      );

      expect(result.success, isFalse);
      expect(result.error, 'Authentication timed out');
      expect(fixture.socketCount, 2);
      expect(fixture.sockets.first.destroyed, isTrue);
      expect(fixture.sockets.last.destroyed, isTrue);
      expect(promptCalls, 1);
    });

    for (final promptText in [
      'Password:',
      "tester@reconnect.example.com's password: ",
      'Password for tester: ',
    ]) {
      test('answers the keyboard-interactive prompt "$promptText" with the '
          'typed password after a timeout', () async {
        final challenges = <SshAuthChallenge>[];
        final responses = <List<String>?>[];
        final request = SSHUserInfoRequest('', '', [
          SSHUserInfoPrompt(promptText, false),
        ]);
        final fixture = await _ReconnectFixture.create(
          promptHandler: (challenge) async {
            challenges.add(challenge);
            return ['typed-secret'];
          },
          steps: [
            (_, onUserInfo) async {
              responses.add(await onUserInfo!(request));
              return Completer<void>().future;
            },
            (_, onUserInfo) async {
              responses.add(await onUserInfo!(request));
            },
          ],
        );

        final result = await fixture.service.connect(
          _ReconnectFixture.shortTimeoutConfig,
        );

        expect(result.success, isTrue);
        expect(fixture.socketCount, 2);
        expect(fixture.sockets.first.destroyed, isTrue);
        expect(responses, [
          ['typed-secret'],
          ['typed-secret'],
        ]);
        expect(challenges, hasLength(1));
      });
    }

    test('asks again when the prompt after a timeout wants something other '
        'than the password', () async {
      var promptCalls = 0;
      final responses = <List<String>?>[];
      final fixture = await _ReconnectFixture.create(
        promptHandler: (_) async => ['answer-${++promptCalls}'],
        steps: [
          (onPassword, _) async {
            await onPassword!();
            return Completer<void>().future;
          },
          (_, onUserInfo) async {
            responses.add(
              await onUserInfo!(
                SSHUserInfoRequest('', '', [
                  SSHUserInfoPrompt('Password reset code:', false),
                ]),
              ),
            );
          },
        ],
      );

      final result = await fixture.service.connect(
        _ReconnectFixture.shortTimeoutConfig,
      );

      expect(result.success, isTrue);
      expect(responses, [
        ['answer-2'],
      ]);
      expect(promptCalls, 2);
    });

    test('does not send the typed password to a changed host key after a '
        'timeout', () async {
      final sentPasswords = <String?>[];
      final fixture = await _ReconnectFixture.create(
        promptHandler: (_) async => ['typed-secret'],
        changedHostKeySocket: 2,
        steps: [
          (onPassword, _) async {
            sentPasswords.add(await onPassword!());
            return Completer<void>().future;
          },
          (onPassword, _) async {
            sentPasswords.add(await onPassword!());
          },
        ],
      );

      final result = await fixture.service.connect(
        _ReconnectFixture.shortTimeoutConfig,
      );

      expect(result.success, isFalse);
      expect(fixture.socketCount, 2);
      expect(sentPasswords, ['typed-secret']);
    });

    for (final (label, ending) in <(String, Future<void> Function())>[
      ('times out', () => Completer<void>().future),
      (
        'drops',
        () => Future<void>.error(
          SSHAuthAbortError('Connection closed before authentication'),
        ),
      ),
    ]) {
      test('forgets the typed password when authentication $label and the '
          'server cannot be reached again', () async {
        var promptCalls = 0;
        SSHPasswordRequestHandler? firstOnPassword;
        final fixture = await _ReconnectFixture.create(
          promptHandler: (_) async => ['answer-${++promptCalls}'],
          refusedSockets: {2},
          reconnectWindow: const Duration(seconds: 1),
          retryDelay: const Duration(seconds: 2),
          steps: [
            (onPassword, _) async {
              firstOnPassword = onPassword;
              await onPassword!();
              return ending();
            },
          ],
        );

        final result = await fixture.service.connect(
          _ReconnectFixture.shortTimeoutConfig,
        );

        expect(result.success, isFalse);
        expect(fixture.socketCount, 2);
        // A password still held would answer this request without asking.
        expect(await firstOnPassword!(), 'answer-2');
        expect(promptCalls, 2);
      });
    }

    test('destroys the socket when the reconnect after a timeout is '
        'cancelled', () async {
      final token = SshConnectionCancellationToken();
      final fixture = await _ReconnectFixture.create(
        promptHandler: (_) async => ['typed-secret'],
        steps: [
          (onPassword, _) async {
            await onPassword!();
            return Completer<void>().future;
          },
          (onPassword, _) async {
            await onPassword!();
            token.cancel();
            return Completer<void>().future;
          },
        ],
      );

      final result = await fixture.service.connect(
        _ReconnectFixture.shortTimeoutConfig,
        cancellationToken: token,
      );

      expect(result.cancelled, isTrue);
      expect(fixture.socketCount, 2);
      expect(fixture.sockets.last.destroyed, isTrue);
      verify(fixture.clients.last.close).called(1);
    });

    test('reconnects to a jump host whose authentication times out', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final knownHostsRepository = KnownHostsRepository(db);
      await _seedTrustedHost(
        knownHostsRepository,
        hostname: 'jump.example.com',
        hostKeyBytes: _JumpReconnectFixture.jumpKey,
      );
      await _seedTrustedHost(
        knownHostsRepository,
        hostname: 'target.example.com',
        hostKeyBytes: _JumpReconnectFixture.targetKey,
      );
      final progress = <String>[];
      final jumpSockets = <_FakeHostKeySocket>[];
      final clients = <MockSshClient>[];
      final service = SshService(
        knownHostsRepository: knownHostsRepository,
        interactiveAuthPromptHandler: (_) async => ['typed-secret'],
        reconnectAfterDropRetryDelay: Duration.zero,
        socketConnector: (host, port, {timeout}) async {
          final socket = _FakeHostKeySocket(_JumpReconnectFixture.jumpKey);
          jumpSockets.add(socket);
          return socket;
        },
        clientFactory:
            (
              socket, {
              required username,
              onVerifyHostKey,
              onPasswordRequest,
              onUserInfoRequest,
              identities,
              keepAliveInterval,
              requirePostQuantum = false,
            }) {
              // The jump host's first sign-in stalls after the password, its
              // second succeeds, and the destination then signs in unasked.
              final index = clients.length;
              final client = MockSshClient();
              clients.add(client);
              when(client.close).thenAnswer((_) async {});
              when(() => client.isClosed).thenReturn(false);
              when(
                () => client.forwardLocal('target.example.com', 22),
              ).thenAnswer(
                (_) async =>
                    _FakeForwardHostKeySocket(_JumpReconnectFixture.targetKey),
              );
              when(() => client.authenticated).thenAnswer((_) async {
                final bytes = await (socket as HostKeySource).hostKeyBytes;
                await onVerifyHostKey!(
                  'ssh-ed25519',
                  _hostKeyCallbackFingerprint(bytes),
                );
                if (index < 2) await onPasswordRequest!();
                if (index == 0) return Completer<void>().future;
              });
              return client;
            },
      );

      final result = await service.connect(
        const SshConnectionConfig(
          hostname: 'target.example.com',
          port: 22,
          username: 'target',
          jumpHost: SshConnectionConfig(
            hostname: 'jump.example.com',
            port: 22,
            username: 'jump',
            connectionTimeout: Duration(milliseconds: 40),
          ),
        ),
        onProgress: (update) => progress.add(update.message),
      );

      expect(result.success, isTrue);
      expect(clients, hasLength(3));
      expect(jumpSockets, hasLength(2));
      expect(jumpSockets.first.destroyed, isTrue);
      expect(jumpSockets.last.destroyed, isFalse);
      expect(
        progress,
        contains('Jump host authentication timed out. Reconnecting…'),
      );
      expect(
        progress,
        isNot(contains('Authentication timed out. Reconnecting…')),
      );
    });

    test(
      'connect rejects a changed trusted host key without retrying',
      () async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final knownHostsRepository = KnownHostsRepository(db);
        final originalHostKey = VerifiedHostKey(
          hostname: 'replace-reject.example.com',
          port: 22,
          keyType: 'ssh-ed25519',
          hostKeyBytes: _ed25519HostKeyBlob([1, 2, 3]),
        );
        final changedHostKeyBytes = _ed25519HostKeyBlob([7, 8, 9]);
        await knownHostsRepository.upsertTrustedHost(
          hostname: originalHostKey.hostname,
          port: originalHostKey.port,
          keyType: originalHostKey.trustedKeyType,
          fingerprint: originalHostKey.fingerprint,
          encodedHostKey: originalHostKey.encodedHostKey,
          resetFirstSeen: true,
        );
        final socket = _FakeHostKeySocket(changedHostKeyBytes);
        final client = MockSshClient();
        var socketCount = 0;
        var clientFactoryCalls = 0;
        var promptCount = 0;

        when(client.close).thenAnswer((_) async {});

        final service = SshService(
          knownHostsRepository: knownHostsRepository,
          hostKeyPromptHandler: (request) async {
            promptCount++;
            expect(request.isReplacement, isTrue);
            return HostKeyTrustDecision.reject;
          },
          socketConnector: (host, port, {timeout}) async {
            socketCount++;
            return socket;
          },
          clientFactory:
              (
                socket, {
                required username,
                onVerifyHostKey,
                onPasswordRequest,
                onUserInfoRequest,
                identities,
                keepAliveInterval,
                requirePostQuantum = false,
              }) {
                clientFactoryCalls++;
                when(() => client.authenticated).thenAnswer((_) async {
                  final bytes = await (socket as HostKeySource).hostKeyBytes;
                  final trusted = await onVerifyHostKey!(
                    'ssh-ed25519',
                    _hostKeyCallbackFingerprint(bytes),
                  );
                  if (!trusted) {
                    return Future<void>.error(
                      SSHHostkeyError('Hostkey verification failed'),
                    );
                  }
                });
                return client;
              },
        );

        const config = SshConnectionConfig(
          hostname: 'replace-reject.example.com',
          port: 22,
          username: 'tester',
        );

        final result = await service.connect(config);

        expect(result.success, isFalse);
        expect(result.error, contains('changed'));
        expect(socketCount, 1);
        expect(clientFactoryCalls, 1);
        expect(promptCount, 1);
        final storedHost = await knownHostsRepository.getByHost(
          'replace-reject.example.com',
          22,
        );
        expect(storedHost, isNotNull);
        expect(storedHost!.hostKey, originalHostKey.encodedHostKey);
      },
    );

    test('connect prompts to replace a changed trusted host key when dartssh2 '
        'aborts auth with SSHHostkeyError', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final knownHostsRepository = KnownHostsRepository(db);
      final originalHostKey = VerifiedHostKey(
        hostname: 'replace-abort-success.example.com',
        port: 22,
        keyType: 'ssh-ed25519',
        hostKeyBytes: _ed25519HostKeyBlob([1, 2, 3]),
      );
      final changedHostKeyBytes = _ed25519HostKeyBlob([7, 8, 9]);
      final changedHostKey = VerifiedHostKey(
        hostname: originalHostKey.hostname,
        port: originalHostKey.port,
        keyType: 'ssh-ed25519',
        hostKeyBytes: changedHostKeyBytes,
      );
      await knownHostsRepository.upsertTrustedHost(
        hostname: originalHostKey.hostname,
        port: originalHostKey.port,
        keyType: originalHostKey.trustedKeyType,
        fingerprint: originalHostKey.fingerprint,
        encodedHostKey: originalHostKey.encodedHostKey,
        resetFirstSeen: true,
      );
      final sockets = [
        _FakeHostKeySocket(changedHostKeyBytes),
        _FakeHostKeySocket(changedHostKeyBytes),
      ];
      final firstClient = MockSshClient();
      final retryClient = MockSshClient();
      var socketIndex = 0;
      var clientIndex = 0;
      var promptCount = 0;

      when(firstClient.close).thenAnswer((_) async {});
      when(retryClient.close).thenAnswer((_) async {});

      final service = SshService(
        knownHostsRepository: knownHostsRepository,
        hostKeyPromptHandler: (request) async {
          promptCount++;
          expect(request.isReplacement, isTrue);
          expect(request.existingKnownHost, isNotNull);
          return HostKeyTrustDecision.replace;
        },
        socketConnector: (host, port, {timeout}) async =>
            sockets[socketIndex++],
        clientFactory:
            (
              socket, {
              required username,
              onVerifyHostKey,
              onPasswordRequest,
              onUserInfoRequest,
              identities,
              keepAliveInterval,
              requirePostQuantum = false,
            }) {
              final client = clientIndex == 0 ? firstClient : retryClient;
              clientIndex++;
              when(() => client.authenticated).thenAnswer((_) async {
                final bytes = await (socket as HostKeySource).hostKeyBytes;
                final trusted = await onVerifyHostKey!(
                  'ssh-ed25519',
                  _hostKeyCallbackFingerprint(bytes),
                );
                if (!trusted) {
                  return Future<void>.error(
                    SSHAuthAbortError(
                      'Connection closed before authentication',
                      SSHHostkeyError('Hostkey verification failed'),
                    ),
                  );
                }
              });
              return client;
            },
      );

      const config = SshConnectionConfig(
        hostname: 'replace-abort-success.example.com',
        port: 22,
        username: 'tester',
      );

      final result = await service.connect(config);

      expect(result.success, isTrue);
      expect(socketIndex, 2);
      expect(clientIndex, 2);
      expect(promptCount, 1);
      final storedHost = await knownHostsRepository.getByHost(
        'replace-abort-success.example.com',
        22,
      );
      expect(storedHost, isNotNull);
      expect(storedHost!.hostKey, changedHostKey.encodedHostKey);
      expect(storedHost.fingerprint, changedHostKey.fingerprint);
    });

    test('connect prompts and rejects a changed trusted host key when dartssh2 '
        'aborts auth with SSHHostkeyError', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final knownHostsRepository = KnownHostsRepository(db);
      final originalHostKey = VerifiedHostKey(
        hostname: 'replace-abort-reject.example.com',
        port: 22,
        keyType: 'ssh-ed25519',
        hostKeyBytes: _ed25519HostKeyBlob([1, 2, 3]),
      );
      final changedHostKeyBytes = _ed25519HostKeyBlob([7, 8, 9]);
      await knownHostsRepository.upsertTrustedHost(
        hostname: originalHostKey.hostname,
        port: originalHostKey.port,
        keyType: originalHostKey.trustedKeyType,
        fingerprint: originalHostKey.fingerprint,
        encodedHostKey: originalHostKey.encodedHostKey,
        resetFirstSeen: true,
      );
      final socket = _FakeHostKeySocket(changedHostKeyBytes);
      final client = MockSshClient();
      var socketCount = 0;
      var clientFactoryCalls = 0;
      var promptCount = 0;

      when(client.close).thenAnswer((_) async {});

      final service = SshService(
        knownHostsRepository: knownHostsRepository,
        hostKeyPromptHandler: (request) async {
          promptCount++;
          expect(request.isReplacement, isTrue);
          return HostKeyTrustDecision.reject;
        },
        socketConnector: (host, port, {timeout}) async {
          socketCount++;
          return socket;
        },
        clientFactory:
            (
              socket, {
              required username,
              onVerifyHostKey,
              onPasswordRequest,
              onUserInfoRequest,
              identities,
              keepAliveInterval,
              requirePostQuantum = false,
            }) {
              clientFactoryCalls++;
              when(() => client.authenticated).thenAnswer((_) async {
                final bytes = await (socket as HostKeySource).hostKeyBytes;
                final trusted = await onVerifyHostKey!(
                  'ssh-ed25519',
                  _hostKeyCallbackFingerprint(bytes),
                );
                if (!trusted) {
                  return Future<void>.error(
                    SSHAuthAbortError(
                      'Connection closed before authentication',
                      SSHHostkeyError('Hostkey verification failed'),
                    ),
                  );
                }
              });
              return client;
            },
      );

      const config = SshConnectionConfig(
        hostname: 'replace-abort-reject.example.com',
        port: 22,
        username: 'tester',
      );

      final result = await service.connect(config);

      expect(result.success, isFalse);
      expect(result.error, contains('changed'));
      expect(socketCount, 1);
      expect(clientFactoryCalls, 1);
      expect(promptCount, 1);
      final storedHost = await knownHostsRepository.getByHost(
        'replace-abort-reject.example.com',
        22,
      );
      expect(storedHost, isNotNull);
      expect(storedHost!.hostKey, originalHostKey.encodedHostKey);
    });

    test('strict first contact distinguishes signature, socket and algorithm failures', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final config = SshConnectionConfig(
        hostname: 'example.com',
        port: 22,
        username: 'tester',
        requirePostQuantum: true,
        privateKey: OpenSSHMlDsa44Ed25519KeyPair.generate('test').toPem(),
      );
      for (final (reason, expected, unreachable) in [
        (
          SSHHostkeyError('Signature verification failed'),
          'Host key verification failed: Signature verification failed',
          false,
        ),
        (
          SSHSocketError(const SocketException('closed')),
          'The SSH connection failed.',
          true,
        ),
        for (final algorithm in ['key exchange', 'host key'])
          (
            SSHInternalError(StateError('No matching $algorithm algorithm')),
            'Post-quantum SSH requires',
            false,
          ),
      ]) {
        final client = MockSshClient();
        when(client.close).thenAnswer((_) async {});
        when(() => client.authenticated).thenAnswer(
          (_) => Future<void>.error(
            SSHAuthAbortError(
              'Connection closed before authentication',
              reason,
            ),
          ),
        );
        final service = SshService(
          knownHostsRepository: KnownHostsRepository(db),
          hostKeyPromptHandler: (_) =>
              fail('Must not prompt for an unverified key'),
          socketConnector: (_, _, {timeout}) async =>
              _DestroyTrackingSocket(_FakeHostKeySocket(Uint8List(0))),
          clientFactory: (
            socket, {
            required username,
            onVerifyHostKey,
            onPasswordRequest,
            onUserInfoRequest,
            identities,
            keepAliveInterval,
            requirePostQuantum = false,
          }) => client,
        );
        final result = await service.connect(config);
        expect(result.success, isFalse);
        expect(result.error, startsWith(expected));
        expect(result.unreachable, unreachable);
        verify(client.close).called(1);
      }
    });

    test('connect reports wrapped SSHHostkeyError without prompting when the '
        'callback did not reject a trusted key', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final knownHostsRepository = KnownHostsRepository(db);
      final originalHostKey = VerifiedHostKey(
        hostname: 'signature-fail.example.com',
        port: 22,
        keyType: 'ssh-ed25519',
        hostKeyBytes: _ed25519HostKeyBlob([1, 2, 3]),
      );
      await knownHostsRepository.upsertTrustedHost(
        hostname: originalHostKey.hostname,
        port: originalHostKey.port,
        keyType: originalHostKey.trustedKeyType,
        fingerprint: originalHostKey.fingerprint,
        encodedHostKey: originalHostKey.encodedHostKey,
        resetFirstSeen: true,
      );
      final socket = _FakeHostKeySocket(originalHostKey.hostKeyBytes);
      final client = MockSshClient();
      var promptCount = 0;

      when(client.close).thenAnswer((_) async {});

      final service = SshService(
        knownHostsRepository: knownHostsRepository,
        hostKeyPromptHandler: (_) async {
          promptCount++;
          return HostKeyTrustDecision.replace;
        },
        socketConnector: (host, port, {timeout}) async => socket,
        clientFactory:
            (
              socket, {
              required username,
              onVerifyHostKey,
              onPasswordRequest,
              onUserInfoRequest,
              identities,
              keepAliveInterval,
              requirePostQuantum = false,
            }) {
              when(() => client.authenticated).thenAnswer(
                (_) => Future<void>.error(
                  SSHAuthAbortError(
                    'Connection closed before authentication',
                    SSHHostkeyError('Signature verification failed'),
                  ),
                ),
              );
              return client;
            },
      );

      const config = SshConnectionConfig(
        hostname: 'signature-fail.example.com',
        port: 22,
        username: 'tester',
      );

      final result = await service.connect(config);

      expect(result.success, isFalse);
      expect(
        result.error,
        'Host key verification failed: Signature verification failed',
      );
      expect(promptCount, 0);
    });

    test('connect surfaces HostKeyVerificationException wrapped in '
        'SSHAuthAbortError(SSHInternalError)', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final knownHostsRepository = KnownHostsRepository(db);
      final probeHostKeyBytes = _ed25519HostKeyBlob([1, 2, 3]);
      final changedHostKeyBytes = _ed25519HostKeyBlob([7, 8, 9]);
      final sockets = [
        _FakeHostKeySocket(probeHostKeyBytes),
        _FakeHostKeySocket(changedHostKeyBytes),
      ];
      final client = MockSshClient();
      var socketIndex = 0;

      when(client.close).thenAnswer((_) async {});

      final service = SshService(
        knownHostsRepository: knownHostsRepository,
        hostKeyPromptHandler: (_) async => HostKeyTrustDecision.trust,
        socketConnector: (host, port, {timeout}) async =>
            sockets[socketIndex++],
        clientFactory:
            (
              socket, {
              required username,
              onVerifyHostKey,
              onPasswordRequest,
              onUserInfoRequest,
              identities,
              keepAliveInterval,
              requirePostQuantum = false,
            }) {
              when(() => client.authenticated).thenAnswer((_) async {
                final bytes = await (socket as HostKeySource).hostKeyBytes;
                try {
                  await onVerifyHostKey!(
                    'ssh-ed25519',
                    _hostKeyCallbackFingerprint(bytes),
                  );
                } on Object catch (error) {
                  return Future<void>.error(
                    SSHAuthAbortError(
                      'Connection closed before authentication',
                      SSHInternalError(error),
                    ),
                  );
                }
              });
              return client;
            },
      );

      const config = SshConnectionConfig(
        hostname: 'race-wrapped.example.com',
        port: 22,
        username: 'tester',
      );

      final result = await service.connect(config);

      expect(result.success, isFalse);
      expect(result.error, contains('changed between verification'));
    });

    test('cancelling a host key prompt ignores a late approval without saving trust', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final repository = KnownHostsRepository(db);
      final prompted = Completer<HostKeyVerificationRequest>();
      final answer = Completer<HostKeyTrustDecision>();
      final token = SshConnectionCancellationToken();
      var sockets = 0;
      final service = SshService(
        knownHostsRepository: repository,
        hostKeyPromptHandler: (request) {
          prompted.complete(request);
          return answer.future;
        },
        socketConnector: (host, port, {timeout}) async {
          sockets++;
          return _FakeHostKeySocket(_ed25519HostKeyBlob([1, 2, 3]));
        },
      );
      const config = SshConnectionConfig(
        hostname: 'staged.example.org',
        port: 22,
        username: 'demo',
      );
      final pending = service.connect(config, cancellationToken: token);
      final request = await prompted.future;
      expect(request.cancellation, same(token.cancelled));
      token.cancel();
      final result = await pending;
      expect(result.cancelled, isTrue);
      answer.complete(HostKeyTrustDecision.trust);
      await Future<void>.delayed(Duration.zero);
      expect(await repository.getByHost(config.hostname, config.port), isNull);
      expect(sockets, 1);
    });

    test('connect fails if host key changes after trust prompt', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final knownHostsRepository = KnownHostsRepository(db);
      final probeHostKeyBytes = _ed25519HostKeyBlob([1, 2, 3]);
      final changedHostKeyBytes = _ed25519HostKeyBlob([7, 8, 9]);
      final sockets = [
        _FakeHostKeySocket(probeHostKeyBytes),
        _FakeHostKeySocket(changedHostKeyBytes),
      ];
      final client = MockSshClient();
      var socketIndex = 0;

      when(client.close).thenAnswer((_) async {});

      final service = SshService(
        knownHostsRepository: knownHostsRepository,
        hostKeyPromptHandler: (_) async => HostKeyTrustDecision.trust,
        socketConnector: (host, port, {timeout}) async =>
            sockets[socketIndex++],
        clientFactory:
            (
              socket, {
              required username,
              onVerifyHostKey,
              onPasswordRequest,
              onUserInfoRequest,
              identities,
              keepAliveInterval,
              requirePostQuantum = false,
            }) {
              when(() => client.authenticated).thenAnswer((_) async {
                final bytes = await (socket as HostKeySource).hostKeyBytes;
                await onVerifyHostKey!(
                  'ssh-ed25519',
                  _hostKeyCallbackFingerprint(bytes),
                );
              });
              return client;
            },
      );

      const config = SshConnectionConfig(
        hostname: 'race.example.com',
        port: 22,
        username: 'tester',
      );

      final result = await service.connect(config);

      expect(result.success, isFalse);
      expect(result.error, contains('changed between verification'));
    });

    for (final (code, reason, unreachable) in [
      (1, 'administratively prohibited', false),
      (2, 'No route to host', true),
    ]) {
      test(
        'refused jump-host forward ($reason) returns a failed connection through cancellation guard',
        () async {
          final fixture = await _AuthenticationFixture.create(
            hostname: 'jump.example.com',
            keyBytes: [1, 2, 3],
          );
          when(() => fixture.client.forwardLocal('target.example.com', 22))
              .thenAnswer(
                (_) => Future<SSHForwardChannel>.error(
                  SSHChannelOpenError(code, reason),
                ),
              );
          final result = await fixture.service.connect(
            const SshConnectionConfig(
              hostname: 'target.example.com',
              port: 22,
              username: 'tester',
              jumpHost: SshConnectionConfig(
                hostname: 'jump.example.com',
                port: 22,
                username: 'tester',
              ),
            ),
            cancellationToken: SshConnectionCancellationToken(),
          );
          expect(result.success, isFalse);
          expect(result.error, contains('refused the tunnel'));
          expect(result.unreachable, unreachable);
          verify(fixture.client.close).called(1);
        },
      );
    }

    test(
      'cancelled channel open consumes late refusal and teardown failure',
      () async {
        final token = SshConnectionCancellationToken();
        final opening = Completer<SSHForwardChannel>();
        final guarded = token.guard(opening.future);
        final checked = expectLater(
          guarded,
          throwsA(isA<SshConnectionCancelledException>()),
        );
        token.cancel();
        await checked;
        opening.completeError(SSHChannelOpenError(1, 'refused'));
        await Future<void>.delayed(Duration.zero);

        final lateChannel = Completer<SSHForwardChannel>();
        final cleanup = token.guard(
          lateChannel.future,
          onAbandonedValue: (_) {
            // ignore: only_throw_errors
            throw SSHStateError('Transport is closed');
          },
        );
        await expectLater(
          cleanup,
          throwsA(isA<SshConnectionCancelledException>()),
        );
        lateChannel.complete(_SingleCloseForwardChannel());
        await Future<void>.delayed(Duration.zero);
      },
    );

    test('connect verifies jump-host and destination host keys', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final knownHostsRepository = KnownHostsRepository(db);
      final jumpSocket = _FakeHostKeySocket(_ed25519HostKeyBlob([1, 2, 3]));
      final targetSocket = _FakeForwardHostKeySocket(
        _ed25519HostKeyBlob([4, 5, 6]),
      );
      final jumpClient = MockSshClient();
      final targetClient = MockSshClient();
      var clientIndex = 0;

      when(() => jumpClient.forwardLocal('target.example.com', 22))
          .thenAnswer(_returnTargetSocket(targetSocket));
      when(jumpClient.close).thenAnswer((_) async {});
      when(targetClient.close).thenAnswer((_) async {});

      final service = SshService(
        knownHostsRepository: knownHostsRepository,
        hostKeyPromptHandler: (_) async => HostKeyTrustDecision.trust,
        socketConnector: (host, port, {timeout}) async {
          expect(host, 'jump.example.com');
          expect(port, 2222);
          return jumpSocket;
        },
        clientFactory:
            (
              socket, {
              required username,
              onVerifyHostKey,
              onPasswordRequest,
              onUserInfoRequest,
              identities,
              keepAliveInterval,
              requirePostQuantum = false,
            }) {
              final client = clientIndex == 0 ? jumpClient : targetClient;
              final hostKeyBytes = socket is HostKeySource
                  ? (socket as HostKeySource).hostKeyBytes
                  : Future<Uint8List>.value(Uint8List(0));
              if (clientIndex == 0) {
                when(() => jumpClient.authenticated).thenAnswer((_) async {
                  final bytes = await hostKeyBytes;
                  await onVerifyHostKey!(
                    'ssh-ed25519',
                    _hostKeyCallbackFingerprint(bytes),
                  );
                });
              } else {
                when(() => targetClient.authenticated).thenAnswer((_) async {
                  final bytes = await hostKeyBytes;
                  await onVerifyHostKey!(
                    'ssh-ed25519',
                    _hostKeyCallbackFingerprint(bytes),
                  );
                });
              }
              clientIndex++;
              return client;
            },
      );

      const config = SshConnectionConfig(
        hostname: 'target.example.com',
        port: 22,
        username: 'target',
        jumpHost: SshConnectionConfig(
          hostname: 'jump.example.com',
          port: 2222,
          username: 'jump',
        ),
      );

      final result = await service.connect(config);

      expect(result.success, isTrue);
      expect(
        await knownHostsRepository.getByHost('jump.example.com', 2222),
        isNotNull,
      );
      expect(
        await knownHostsRepository.getByHost('target.example.com', 22),
        isNotNull,
      );
    });

    test('connect uses one connection per pretrusted jump-host hop', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final knownHostsRepository = KnownHostsRepository(db);
      final jumpHostKeyBytes = _ed25519HostKeyBlob([1, 2, 3]);
      final targetHostKeyBytes = _ed25519HostKeyBlob([4, 5, 6]);
      final jumpHostKey = VerifiedHostKey(
        hostname: 'jump-trusted.example.com',
        port: 2222,
        keyType: 'ssh-ed25519',
        hostKeyBytes: jumpHostKeyBytes,
      );
      final targetHostKey = VerifiedHostKey(
        hostname: 'target-trusted.example.com',
        port: 22,
        keyType: 'ssh-ed25519',
        hostKeyBytes: targetHostKeyBytes,
      );
      for (final hostKey in [jumpHostKey, targetHostKey]) {
        await knownHostsRepository.upsertTrustedHost(
          hostname: hostKey.hostname,
          port: hostKey.port,
          keyType: hostKey.trustedKeyType,
          fingerprint: hostKey.fingerprint,
          encodedHostKey: hostKey.encodedHostKey,
          resetFirstSeen: true,
        );
      }

      final jumpSocket = _FakeHostKeySocket(jumpHostKeyBytes);
      final targetSocket = _FakeForwardHostKeySocket(targetHostKeyBytes);
      final jumpClient = MockSshClient();
      final targetClient = MockSshClient();
      var socketConnectCount = 0;
      var forwardCount = 0;
      var clientIndex = 0;
      var promptCount = 0;

      when(() => jumpClient.forwardLocal('target-trusted.example.com', 22))
          .thenAnswer((_) async {
            forwardCount++;
            return targetSocket;
          });
      when(jumpClient.close).thenAnswer((_) async {});
      when(targetClient.close).thenAnswer((_) async {});

      final service = SshService(
        knownHostsRepository: knownHostsRepository,
        hostKeyPromptHandler: (_) async {
          promptCount++;
          return HostKeyTrustDecision.reject;
        },
        socketConnector: (host, port, {timeout}) async {
          expect(host, 'jump-trusted.example.com');
          expect(port, 2222);
          socketConnectCount++;
          return jumpSocket;
        },
        clientFactory:
            (
              socket, {
              required username,
              onVerifyHostKey,
              onPasswordRequest,
              onUserInfoRequest,
              identities,
              keepAliveInterval,
              requirePostQuantum = false,
            }) {
              final client = clientIndex == 0 ? jumpClient : targetClient;
              final hostKeyBytes = (socket as HostKeySource).hostKeyBytes;
              clientIndex++;
              when(() => client.authenticated).thenAnswer((_) async {
                final bytes = await hostKeyBytes;
                final trusted = await onVerifyHostKey!(
                  'ssh-ed25519',
                  _hostKeyCallbackFingerprint(bytes),
                );
                expect(trusted, isTrue);
              });
              return client;
            },
      );

      const config = SshConnectionConfig(
        hostname: 'target-trusted.example.com',
        port: 22,
        username: 'target',
        jumpHost: SshConnectionConfig(
          hostname: 'jump-trusted.example.com',
          port: 2222,
          username: 'jump',
        ),
      );

      final result = await service.connect(config);

      expect(result.success, isTrue);
      expect(socketConnectCount, 1);
      expect(forwardCount, 1);
      expect(clientIndex, 2);
      expect(promptCount, 0);
    });

    test(
      'connect persists accepted TOFU trust before authentication succeeds',
      () async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final knownHostsRepository = KnownHostsRepository(db);
        final socket = _FakeHostKeySocket(_ed25519HostKeyBlob([7, 8, 9]));
        final client = MockSshClient();

        when(client.close).thenAnswer((_) async {});

        final service = SshService(
          knownHostsRepository: knownHostsRepository,
          hostKeyPromptHandler: (_) async => HostKeyTrustDecision.trust,
          socketConnector: (host, port, {timeout}) async => socket,
          clientFactory:
              (
                socket, {
                required username,
                onVerifyHostKey,
                onPasswordRequest,
                onUserInfoRequest,
                identities,
                keepAliveInterval,
                requirePostQuantum = false,
              }) {
                when(() => client.authenticated).thenAnswer((_) async {
                  final bytes = await (socket as HostKeySource).hostKeyBytes;
                  await onVerifyHostKey!(
                    'ssh-ed25519',
                    _hostKeyCallbackFingerprint(bytes),
                  );
                  return Future<void>.error(
                    SSHAuthFailError('Authentication failed'),
                  );
                });
                return client;
              },
        );

        const config = SshConnectionConfig(
          hostname: 'persist.example.com',
          port: 22,
          username: 'tester',
        );

        final result = await service.connect(config);

        expect(result.success, isFalse);
        expect(
          await knownHostsRepository.getByHost('persist.example.com', 22),
          isNotNull,
        );
      },
    );

    test(
      'connect preserves an existing host key when replacement auth fails',
      () async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final knownHostsRepository = KnownHostsRepository(db);
        final originalHostKey = VerifiedHostKey(
          hostname: 'replace.example.com',
          port: 22,
          keyType: 'ssh-ed25519',
          hostKeyBytes: _ed25519HostKeyBlob([1, 2, 3]),
        );
        await knownHostsRepository.upsertTrustedHost(
          hostname: originalHostKey.hostname,
          port: originalHostKey.port,
          keyType: originalHostKey.trustedKeyType,
          fingerprint: originalHostKey.fingerprint,
          encodedHostKey: originalHostKey.encodedHostKey,
          resetFirstSeen: true,
        );

        final changedHostKeyBytes = _ed25519HostKeyBlob([7, 8, 9]);
        final sockets = [
          _FakeHostKeySocket(changedHostKeyBytes),
          _FakeHostKeySocket(changedHostKeyBytes),
        ];
        final firstClient = MockSshClient();
        final retryClient = MockSshClient();
        var socketIndex = 0;
        var clientIndex = 0;

        when(firstClient.close).thenAnswer((_) async {});
        when(retryClient.close).thenAnswer((_) async {});

        final service = SshService(
          knownHostsRepository: knownHostsRepository,
          hostKeyPromptHandler: (_) async => HostKeyTrustDecision.replace,
          socketConnector: (host, port, {timeout}) async =>
              sockets[socketIndex++],
          clientFactory:
              (
                socket, {
                required username,
                onVerifyHostKey,
                onPasswordRequest,
                onUserInfoRequest,
                identities,
                keepAliveInterval,
                requirePostQuantum = false,
              }) {
                final client = clientIndex == 0 ? firstClient : retryClient;
                final shouldFailAuth = clientIndex == 1;
                clientIndex++;
                when(() => client.authenticated).thenAnswer((_) async {
                  final bytes = await (socket as HostKeySource).hostKeyBytes;
                  final trusted = await onVerifyHostKey!(
                    'ssh-ed25519',
                    _hostKeyCallbackFingerprint(bytes),
                  );
                  if (!trusted) {
                    return Future<void>.error(
                      SSHHostkeyError('Hostkey verification failed'),
                    );
                  }
                  if (shouldFailAuth) {
                    return Future<void>.error(
                      SSHAuthFailError('Authentication failed'),
                    );
                  }
                });
                return client;
              },
        );

        const config = SshConnectionConfig(
          hostname: 'replace.example.com',
          port: 22,
          username: 'tester',
        );

        final result = await service.connect(config);

        expect(result.success, isFalse);
        expect(socketIndex, 2);
        expect(clientIndex, 2);
        final storedHost = await knownHostsRepository.getByHost(
          'replace.example.com',
          22,
        );
        expect(storedHost, isNotNull);
        expect(storedHost!.hostKey, originalHostKey.encodedHostKey);
        expect(storedHost.fingerprint, originalHostKey.fingerprint);
      },
    );

    test('sessions map is unmodifiable', () {
      expect(() => sshService.sessions.clear(), throwsUnsupportedError);
    });
  });

  group('connectToHost SSID-based jump host bypass', () {
    Future<int> seedHostWithJump(
      AppDatabase db, {
      String? skipJumpHostOnSsids,
    }) async {
      final jumpHostId = await db
          .into(db.hosts)
          .insert(
            HostsCompanion.insert(
              label: 'Bastion',
              hostname: 'bastion.example.com',
              username: 'bastion',
            ),
          );
      return db
          .into(db.hosts)
          .insert(
            HostsCompanion.insert(
              label: 'Target',
              hostname: 'target.example.com',
              username: 'target',
              jumpHostId: Value(jumpHostId),
              skipJumpHostOnSsids: Value(skipJumpHostOnSsids),
            ),
          );
    }

    test('uses jump host when no SSIDs are configured', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final encryption = SecretEncryptionService.forTesting();
      final hostRepo = HostRepository(db, encryption);
      final keyRepo = KeyRepository(db, encryption);
      final wifiNetworkService = _StubWifiNetworkService('home');
      final service = _CapturingSshService(
        hostRepository: hostRepo,
        keyRepository: keyRepo,
        wifiNetworkService: wifiNetworkService,
      );

      final hostId = await seedHostWithJump(db);
      await service.connectToHost(hostId);

      expect(service.capturedConfig?.jumpHost, isNotNull);
      expect(wifiNetworkService.requestPermissionCallCount, 0);
      expect(wifiNetworkService.getCurrentSsidCallCount, 0);
    });

    test('uses jump host when current SSID is not in skip list', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final encryption = SecretEncryptionService.forTesting();
      final hostRepo = HostRepository(db, encryption);
      final keyRepo = KeyRepository(db, encryption);
      final wifiNetworkService = _StubWifiNetworkService('cafe');
      final service = _CapturingSshService(
        hostRepository: hostRepo,
        keyRepository: keyRepo,
        wifiNetworkService: wifiNetworkService,
      );

      final hostId = await seedHostWithJump(
        db,
        skipJumpHostOnSsids: 'home\noffice',
      );
      await service.connectToHost(hostId);

      expect(service.capturedConfig?.jumpHost, isNotNull);
      expect(service.capturedConfig?.hostname, 'target.example.com');
      expect(wifiNetworkService.requestPermissionCallCount, 1);
      expect(wifiNetworkService.getCurrentSsidCallCount, 1);
    });

    test('skips jump host when current SSID is in skip list', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final encryption = SecretEncryptionService.forTesting();
      final hostRepo = HostRepository(db, encryption);
      final keyRepo = KeyRepository(db, encryption);
      final wifiNetworkService = _StubWifiNetworkService('home');
      final service = _CapturingSshService(
        hostRepository: hostRepo,
        keyRepository: keyRepo,
        wifiNetworkService: wifiNetworkService,
      );

      final hostId = await seedHostWithJump(
        db,
        skipJumpHostOnSsids: 'home\noffice',
      );
      await service.connectToHost(hostId);

      expect(service.capturedConfig, isNotNull);
      expect(service.capturedConfig!.jumpHost, isNull);
      expect(service.capturedConfig!.hostname, 'target.example.com');
      expect(wifiNetworkService.requestPermissionCallCount, 1);
      expect(wifiNetworkService.getCurrentSsidCallCount, 1);
    });

    test('uses jump host when Wi-Fi permission is denied', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final encryption = SecretEncryptionService.forTesting();
      final hostRepo = HostRepository(db, encryption);
      final keyRepo = KeyRepository(db, encryption);
      final wifiNetworkService = _StubWifiNetworkService(
        'home',
        permissionStatus: WifiPermissionStatus.denied,
      );
      final service = _CapturingSshService(
        hostRepository: hostRepo,
        keyRepository: keyRepo,
        wifiNetworkService: wifiNetworkService,
      );

      final hostId = await seedHostWithJump(db, skipJumpHostOnSsids: 'home');
      await service.connectToHost(hostId);

      expect(service.capturedConfig?.jumpHost, isNotNull);
      expect(wifiNetworkService.requestPermissionCallCount, 1);
      expect(wifiNetworkService.getCurrentSsidCallCount, 0);
    });

    test('uses jump host when the Wi-Fi permission never answers', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final encryption = SecretEncryptionService.forTesting();
      final hostRepo = HostRepository(db, encryption);
      final keyRepo = KeyRepository(db, encryption);
      final wifiNetworkService = _StubWifiNetworkService(
        'home',
        permissionReply: () => Completer<WifiPermissionStatus>().future,
      );
      final service = _CapturingSshService(
        hostRepository: hostRepo,
        keyRepository: keyRepo,
        wifiNetworkService: wifiNetworkService,
        wifiPermissionTimeout: const Duration(milliseconds: 20),
      );
      final messages = <String?>[];

      final hostId = await seedHostWithJump(db, skipJumpHostOnSsids: 'home');
      await service
          .connectToHost(
            hostId,
            onProgress: (update) => messages.add(update.message),
          )
          .timeout(const Duration(seconds: 5));

      expect(service.capturedConfig?.jumpHost, isNotNull);
      expect(wifiNetworkService.getCurrentSsidCallCount, 0);
      expect(
        messages,
        contains('Location permission check timed out. Using jump host…'),
      );
    });

    test('uses jump host and reports a non-fatal when the permissions channel '
        'is missing', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final encryption = SecretEncryptionService.forTesting();
      final hostRepo = HostRepository(db, encryption);
      final keyRepo = KeyRepository(db, encryption);
      final wifiNetworkService = _StubWifiNetworkService(
        'home',
        permissionReply: () =>
            Future.error(MissingPluginException('No implementation found')),
      );
      final reported = <Object>[];
      final service = _CapturingSshService(
        hostRepository: hostRepo,
        keyRepository: keyRepo,
        wifiNetworkService: wifiNetworkService,
        onNonFatalError: (error, _) => reported.add(error),
      );

      final hostId = await seedHostWithJump(db, skipJumpHostOnSsids: 'home');
      final result = await service.connectToHost(hostId);

      expect(result.error, 'stubbed');
      expect(service.capturedConfig?.jumpHost, isNotNull);
      expect(wifiNetworkService.getCurrentSsidCallCount, 0);
      expect(reported, [isA<MissingPluginException>()]);
    });

    test('uses jump host when only approximate location is allowed', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final encryption = SecretEncryptionService.forTesting();
      final hostRepo = HostRepository(db, encryption);
      final keyRepo = KeyRepository(db, encryption);
      final wifiNetworkService = _StubWifiNetworkService(
        'home',
        permissionStatus: WifiPermissionStatus.approximate,
      );
      final service = _CapturingSshService(
        hostRepository: hostRepo,
        keyRepository: keyRepo,
        wifiNetworkService: wifiNetworkService,
      );
      final messages = <String?>[];

      final hostId = await seedHostWithJump(db, skipJumpHostOnSsids: 'home');
      await service.connectToHost(
        hostId,
        onProgress: (update) => messages.add(update.message),
      );

      expect(service.capturedConfig?.jumpHost, isNotNull);
      expect(wifiNetworkService.getCurrentSsidCallCount, 0);
      expect(messages, contains('Precise location is off. Using jump host…'));
    });

    test('uses jump host when SSID detection returns null', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final encryption = SecretEncryptionService.forTesting();
      final hostRepo = HostRepository(db, encryption);
      final keyRepo = KeyRepository(db, encryption);
      final wifiNetworkService = _StubWifiNetworkService(null);
      final service = _CapturingSshService(
        hostRepository: hostRepo,
        keyRepository: keyRepo,
        wifiNetworkService: wifiNetworkService,
      );

      final hostId = await seedHostWithJump(db, skipJumpHostOnSsids: 'home');
      await service.connectToHost(hostId);

      expect(service.capturedConfig?.jumpHost, isNotNull);
      expect(wifiNetworkService.requestPermissionCallCount, 1);
      expect(wifiNetworkService.getCurrentSsidCallCount, 1);
    });
  });

  group('connectToHost jump host chains', () {
    Future<int> insertHost(
      AppDatabase db,
      String name, {
      int? jumpHostId,
      String? skipJumpHostOnSsids,
    }) => db
        .into(db.hosts)
        .insert(
          HostsCompanion.insert(
            label: name,
            hostname: '$name.example.com',
            username: name,
            jumpHostId: Value(jumpHostId),
            skipJumpHostOnSsids: Value(skipJumpHostOnSsids),
          ),
        );

    _CapturingSshService buildService(
      AppDatabase db, {
      _StubWifiNetworkService? wifi,
    }) {
      final encryption = SecretEncryptionService.forTesting();
      return _CapturingSshService(
        hostRepository: HostRepository(db, encryption),
        keyRepository: KeyRepository(db, encryption),
        wifiNetworkService: wifi ?? _StubWifiNetworkService('cafe'),
      );
    }

    test('follows a jump host’s own jump host', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final service = buildService(db);
      final outer = await insertHost(db, 'outer');
      final inner = await insertHost(db, 'inner', jumpHostId: outer);
      final target = await insertHost(db, 'target', jumpHostId: inner);

      await service.connectToHost(target);

      final config = service.capturedConfig!;
      expect(config.hostname, 'target.example.com');
      expect(config.jumpHost!.hostname, 'inner.example.com');
      expect(config.jumpHost!.jumpHost!.hostname, 'outer.example.com');
      expect(config.jumpHost!.jumpHost!.jumpHost, isNull);
    });

    test('a loop through the target keeps the single-hop behaviour', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final service = buildService(db);
      final a = await insertHost(db, 'a');
      final b = await insertHost(db, 'b', jumpHostId: a);
      await (db.update(db.hosts)..where((h) => h.id.equals(a))).write(
        HostsCompanion(jumpHostId: Value(b)),
      );

      await service.connectToHost(a);

      final config = service.capturedConfig!;
      expect(config.hostname, 'a.example.com');
      expect(config.jumpHost!.hostname, 'b.example.com');
      expect(config.jumpHost!.jumpHost, isNull);
    });

    test(
      'a loop between jump hosts falls back to the first hop only',
      () async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final service = buildService(db);
        final j = await insertHost(db, 'j');
        final k = await insertHost(db, 'k', jumpHostId: j);
        await (db.update(db.hosts)..where((h) => h.id.equals(j))).write(
          HostsCompanion(jumpHostId: Value(k)),
        );
        final target = await insertHost(db, 'target', jumpHostId: j);

        await service.connectToHost(target);

        // As before chains were followed: T through J, with J dialled directly.
        final jump = service.capturedConfig!.jumpHost!;
        expect(jump.hostname, 'j.example.com');
        expect(jump.jumpHost, isNull);
      },
    );

    test('a chain longer than eight hops fails instead of dialling', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final service = buildService(db);
      int? previous;
      for (var i = 9; i >= 1; i--) {
        previous = await insertHost(db, 'h$i', jumpHostId: previous);
      }
      final target = await insertHost(db, 'target', jumpHostId: previous);

      final result = await service.connectToHost(target);

      expect(service.capturedConfig, isNull);
      expect(result.success, isFalse);
      expect(result.error, contains('more than 8'));
    });

    test('exactly eight hops still connect', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final service = buildService(db);
      int? previous;
      for (var i = 8; i >= 1; i--) {
        previous = await insertHost(db, 'h$i', jumpHostId: previous);
      }
      final target = await insertHost(db, 'target', jumpHostId: previous);

      await service.connectToHost(target);

      var hops = 0;
      for (
        var c = service.capturedConfig!.jumpHost;
        c != null;
        c = c.jumpHost
      ) {
        hops++;
      }
      expect(hops, 8);
    });

    test('Test Connection counts the edited host as the chain start', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final service = buildService(db);
      final edited = await insertHost(db, 'edited');
      final jump = await insertHost(db, 'jump', jumpHostId: edited);

      // Saving `edited` with `jump` as its jump host makes a loop, so a real
      // connection dials `jump` directly; Test Connection must match.
      final config = await service.buildJumpHostChainConfig(
        jump,
        fromHostId: edited,
      );

      expect(config!.hostname, 'jump.example.com');
      expect(config.jumpHost, isNull);
    });

    test('Test Connection builds the same multi-hop chain', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final service = buildService(db);
      final outer = await insertHost(db, 'outer');
      final inner = await insertHost(db, 'inner', jumpHostId: outer);

      final config = await service.buildJumpHostChainConfig(inner);

      expect(config!.hostname, 'inner.example.com');
      expect(config.jumpHost!.hostname, 'outer.example.com');
    });

    test('a hop’s Wi-Fi skip list bypasses only its own jump', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final wifi = _StubWifiNetworkService('home');
      final service = buildService(db, wifi: wifi);
      final outer = await insertHost(db, 'outer');
      final inner = await insertHost(
        db,
        'inner',
        jumpHostId: outer,
        skipJumpHostOnSsids: 'home',
      );
      final target = await insertHost(db, 'target', jumpHostId: inner);

      await service.connectToHost(target);

      final jump = service.capturedConfig!.jumpHost!;
      expect(jump.hostname, 'inner.example.com');
      expect(jump.jumpHost, isNull);
      expect(wifi.requestPermissionCallCount, 1);
    });

    test(
      'a hop that skips its jump on this Wi-Fi never closes a loop',
      () async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final service = buildService(db, wifi: _StubWifiNetworkService('home'));
        // T → J → K → J, but K dials directly on "home", so the route is
        // device → K → J → T and the loop is never reached.
        final j = await insertHost(db, 'j');
        final k = await insertHost(
          db,
          'k',
          jumpHostId: j,
          skipJumpHostOnSsids: 'home',
        );
        await (db.update(db.hosts)..where((h) => h.id.equals(j))).write(
          HostsCompanion(jumpHostId: Value(k)),
        );
        final target = await insertHost(db, 'target', jumpHostId: j);

        await service.connectToHost(target);

        final jump = service.capturedConfig!.jumpHost!;
        expect(jump.hostname, 'j.example.com');
        expect(jump.jumpHost!.hostname, 'k.example.com');
        expect(jump.jumpHost!.jumpHost, isNull);
      },
    );

    test(
      'a bypass that trims a ninth hop leaves a chain that connects',
      () async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        final service = buildService(db, wifi: _StubWifiNetworkService('home'));
        int? previous;
        for (var i = 9; i >= 1; i--) {
          previous = await insertHost(
            db,
            'h$i',
            jumpHostId: previous,
            // h8 skips its jump (h9) on this network.
            skipJumpHostOnSsids: i == 8 ? 'home' : null,
          );
        }
        final target = await insertHost(db, 'target', jumpHostId: previous);

        await service.connectToHost(target);

        // Dialled, rather than refused as a chain over eight hops.
        expect(service.capturedConfig, isNotNull);
        var hops = 0;
        SshConnectionConfig? last;
        for (
          var c = service.capturedConfig!.jumpHost;
          c != null;
          c = c.jumpHost
        ) {
          hops++;
          last = c;
        }
        expect(hops, 8);
        expect(last!.hostname, 'h8.example.com');
      },
    );
  });

  group('connection cancellation', () {
    test('cancels a stalled socket connection without waiting', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final socketRequested = Completer<void>();
      final stalledSocket = Completer<SSHSocket>();
      addTearDown(() {
        if (!stalledSocket.isCompleted) {
          stalledSocket.complete(_FakeHostKeySocket(_ed25519HostKeyBlob([9])));
        }
      });
      var clientFactoryCalls = 0;

      final service = SshService(
        knownHostsRepository: KnownHostsRepository(db),
        socketConnector: (host, port, {timeout}) {
          if (!socketRequested.isCompleted) {
            socketRequested.complete();
          }
          return stalledSocket.future;
        },
        clientFactory:
            (
              socket, {
              required username,
              onVerifyHostKey,
              onPasswordRequest,
              onUserInfoRequest,
              identities,
              keepAliveInterval,
              requirePostQuantum = false,
            }) {
              clientFactoryCalls++;
              return MockSshClient();
            },
      );

      final token = SshConnectionCancellationToken();
      const config = SshConnectionConfig(
        hostname: 'stalled.example.com',
        port: 22,
        username: 'tester',
        connectionTimeout: Duration(minutes: 10),
      );

      final pending = service.connect(config, cancellationToken: token);
      await socketRequested.future;
      token.cancel();
      final result = await pending;

      expect(result.cancelled, isTrue);
      expect(result.success, isFalse);
      expect(result.error, 'Connection cancelled');
      expect(clientFactoryCalls, 0);
    });

    test('destroys a socket that arrives after cancellation', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final socketRequested = Completer<void>();
      final stalledSocket = Completer<SSHSocket>();
      final lateSocket = _DestroyTrackingSocket(
        _FakeHostKeySocket(_ed25519HostKeyBlob([3, 2, 1])),
      );

      final service = SshService(
        knownHostsRepository: KnownHostsRepository(db),
        socketConnector: (host, port, {timeout}) {
          if (!socketRequested.isCompleted) {
            socketRequested.complete();
          }
          return stalledSocket.future;
        },
      );

      final token = SshConnectionCancellationToken();
      const config = SshConnectionConfig(
        hostname: 'late-socket.example.com',
        port: 22,
        username: 'tester',
      );

      final pending = service.connect(config, cancellationToken: token);
      await socketRequested.future;
      token.cancel();
      final result = await pending;
      stalledSocket.complete(lateSocket);
      await pumpEventQueue();

      expect(result.cancelled, isTrue);
      expect(lateSocket.destroyed, isTrue);
    });

    test('cancels a stalled authentication and closes the client', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final knownHostsRepository = KnownHostsRepository(db);
      final hostKeyBytes = _ed25519HostKeyBlob([7, 7, 7]);
      await _seedTrustedHost(
        knownHostsRepository,
        hostname: 'slow-auth.example.com',
        hostKeyBytes: hostKeyBytes,
      );
      final client = MockSshClient();
      final authenticationStarted = Completer<void>();
      when(() => client.authenticated).thenAnswer((_) {
        if (!authenticationStarted.isCompleted) {
          authenticationStarted.complete();
        }
        return Completer<void>().future;
      });
      when(client.close).thenAnswer((_) async {});

      final service = SshService(
        knownHostsRepository: knownHostsRepository,
        socketConnector: (host, port, {timeout}) async =>
            _FakeHostKeySocket(hostKeyBytes),
        clientFactory: (
          socket, {
          required username,
          onVerifyHostKey,
          onPasswordRequest,
          onUserInfoRequest,
          identities,
          keepAliveInterval,
          requirePostQuantum = false,
        }) => client,
      );

      final token = SshConnectionCancellationToken();
      const config = SshConnectionConfig(
        hostname: 'slow-auth.example.com',
        port: 22,
        username: 'tester',
        connectionTimeout: Duration(minutes: 10),
      );

      final pending = service.connect(config, cancellationToken: token);
      await authenticationStarted.future;
      token.cancel();
      final result = await pending;

      expect(result.cancelled, isTrue);
      expect(result.client, isNull);
      verify(client.close).called(1);
    });

    test(
      'returns cancelled before connecting when already cancelled',
      () async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        var socketConnectorCalls = 0;

        final service = SshService(
          knownHostsRepository: KnownHostsRepository(db),
          socketConnector: (host, port, {timeout}) async {
            socketConnectorCalls++;
            return _FakeHostKeySocket(_ed25519HostKeyBlob([1]));
          },
        );

        final token = SshConnectionCancellationToken()..cancel();
        const config = SshConnectionConfig(
          hostname: 'precancelled.example.com',
          port: 22,
          username: 'tester',
        );

        final result = await service.connect(config, cancellationToken: token);

        expect(result.cancelled, isTrue);
        expect(socketConnectorCalls, 0);
      },
    );

    test('connectToHost does not register a cancelled session', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final encryption = SecretEncryptionService.forTesting();
      final hostRepo = HostRepository(db, encryption);
      final hostId = await hostRepo.insert(
        HostsCompanion.insert(
          label: 'stalled',
          hostname: 'stalled.example.com',
          username: 'tester',
        ),
      );
      final socketRequested = Completer<void>();
      final stalledSocket = Completer<SSHSocket>();
      addTearDown(() {
        if (!stalledSocket.isCompleted) {
          stalledSocket.complete(_FakeHostKeySocket(_ed25519HostKeyBlob([5])));
        }
      });

      final service = SshService(
        hostRepository: hostRepo,
        keyRepository: KeyRepository(db, encryption),
        knownHostsRepository: KnownHostsRepository(db),
        socketConnector: (host, port, {timeout}) {
          if (!socketRequested.isCompleted) {
            socketRequested.complete();
          }
          return stalledSocket.future;
        },
      );

      final token = SshConnectionCancellationToken();
      final pending = service.connectToHost(hostId, cancellationToken: token);
      await socketRequested.future;
      token.cancel();
      final result = await pending;

      expect(result.cancelled, isTrue);
      expect(result.connectionId, isNull);
      expect(service.sessions, isEmpty);
    });
  });

  group('SshSession SFTP client lifecycle', () {
    late MockSshClient client;
    late SshSession session;
    late MockSftpClient oldClient;
    late MockSftpClient replacement;

    setUp(() {
      client = MockSshClient();
      oldClient = MockSftpClient();
      replacement = MockSftpClient();
      when(client.close).thenAnswer((_) async {});
      when(oldClient.close).thenAnswer((_) async {});
      when(replacement.close).thenAnswer((_) async {});
      session = SshSession(
        connectionId: 91,
        hostId: 2,
        client: client,
        config: const SshConnectionConfig(
          hostname: 'example.com',
          port: 22,
          username: 'tester',
        ),
      );
    });

    tearDown(() => session.close());

    test('concurrent SFTP opens share one client and cache it', () async {
      final open = Completer<SftpClient>();
      when(client.sftp).thenAnswer((_) => open.future);

      final first = session.sftp();
      final second = session.sftp();
      expect(second, same(first));
      open.complete(oldClient);

      expect(await first, same(oldClient));
      expect(await second, same(oldClient));
      expect(await session.sftp(), same(oldClient));
      verify(client.sftp).called(1);
      verifyNever(oldClient.close);

      session.discardSftpClient(await first);

      verify(oldClient.close).called(1);
    });

    for (final oldCompletesFirst in [true, false]) {
      test(
        'invalidated SFTP open rejects all waiters and preserves replacement '
        'when old completes ${oldCompletesFirst ? 'first' : 'last'}',
        () async {
          final oldOpen = Completer<SftpClient>();
          final newOpen = Completer<SftpClient>();
          var opens = 0;
          when(
            client.sftp,
          ).thenAnswer((_) => opens++ == 0 ? oldOpen.future : newOpen.future);
          final oldFuture = session.sftp();
          final first = expectLater(oldFuture, throwsA(isA<SSHStateError>()));
          final second = expectLater(
            session.sftp(),
            throwsA(isA<SSHStateError>()),
          );

          session.discardSftpOpen(oldFuture);
          final next = session.sftp();
          if (oldCompletesFirst) {
            oldOpen.complete(oldClient);
            await Future.wait([first, second]);
            newOpen.complete(replacement);
          } else {
            newOpen.complete(replacement);
            expect(await next, same(replacement));
            oldOpen.complete(oldClient);
            await Future.wait([first, second]);
          }

          expect(await next, same(replacement));
          expect(await session.sftp(), same(replacement));
          verify(oldClient.close).called(1);
          verifyNever(replacement.close);
          verify(client.sftp).called(2);
        },
      );
    }

    test('null SFTP cleanup preserves pending and cached clients', () async {
      final open = Completer<SftpClient>();
      when(client.sftp).thenAnswer((_) => open.future);
      final pending = session.sftp();

      session.discardSftpClient(null);
      expect(session.sftp(), same(pending));
      open.complete(replacement);
      expect(await pending, same(replacement));

      session.discardSftpClient(null);
      expect(await session.sftp(), same(replacement));
      verifyNever(replacement.close);
      verify(client.sftp).called(1);
    });

    test('discarding a completed SFTP open releases its client', () async {
      when(client.sftp).thenAnswer((_) async => oldClient);
      final open = session.sftp();
      await open;

      session.discardSftpOpen(open);
      await pumpEventQueue();

      verify(oldClient.close).called(1);
      when(client.sftp).thenAnswer((_) async => replacement);
      expect(await session.sftp(), same(replacement));
    });

    test('shutdown closes the cached SFTP client', () async {
      when(client.sftp).thenAnswer((_) async => oldClient);
      await session.sftp();

      await session.close();

      verify(oldClient.close).called(1);
    });

    test('stale SFTP discard closes only the supplied client', () async {
      when(client.sftp).thenAnswer((_) async => replacement);
      await session.sftp();

      session.discardSftpClient(oldClient);

      verify(oldClient.close).called(1);
      verifyNever(replacement.close);
      expect(await session.sftp(), same(replacement));
      verify(client.sftp).called(1);
    });

    for (final standalone in [false, true]) {
      test('closes late ${standalone ? 'standalone' : 'shared'} SFTP client '
          'after session shutdown', () async {
        final open = Completer<SftpClient>();
        when(client.sftp).thenAnswer((_) => open.future);
        final result = expectLater(
          standalone ? session.openStandaloneSftp() : session.sftp(),
          throwsA(isA<SSHStateError>()),
        );

        await session.close();
        open.complete(oldClient);
        await result;

        verify(oldClient.close).called(1);
      });
    }

    test('rejects shared and standalone SFTP opens after shutdown', () async {
      when(client.sftp).thenAnswer((_) async => oldClient);
      await session.close();

      await expectLater(session.sftp(), throwsA(isA<SSHStateError>()));
      await expectLater(
        session.openStandaloneSftp(),
        throwsA(isA<SSHStateError>()),
      );

      verifyNever(client.sftp);
    });

    test(
      'does not retry SFTP negotiation after shutdown during backoff',
      () async {
        var opens = 0;
        when(client.sftp).thenAnswer((_) {
          if (opens++ == 0) {
            return Future<SftpClient>.error(
              SSHChannelOpenError(2, 'open failed'),
            );
          }
          return Future.value(oldClient);
        });
        final result = expectLater(
          session.sftp(),
          throwsA(isA<SSHStateError>()),
        );
        await pumpEventQueue();

        await session.close();
        await result;

        verify(client.sftp).called(1);
      },
    );

    test(
      'evicts cached SFTP client once closed and opens a replacement',
      () async {
        final controller = SSHChannelController(
          localId: 10,
          localMaximumPacketSize: 32768,
          localInitialWindowSize: 1 << 20,
          remoteId: 11,
          remoteInitialWindowSize: 1 << 20,
          remoteMaximumPacketSize: 32768,
          sendMessage: (_) {},
        );
        final realSftp = SftpClient(controller.channel);
        var opens = 0;
        when(client.sftp)
            .thenAnswer((_) async => opens++ == 0 ? realSftp : replacement);

        expect(await session.sftp(), same(realSftp));
        expect(await session.sftp(), same(realSftp));
        verify(client.sftp).called(1);

        realSftp.close().ignore();
        controller.channel.destroy();
        await pumpEventQueue();
        expect(realSftp.isClosed, isTrue);

        expect(await session.sftp(), same(replacement));
        verify(client.sftp).called(1);
      },
    );

    test(
      'session close does not hang indefinitely when SSHClient.close stalls',
      () async {
        when(client.close).thenAnswer((_) => Completer<void>().future);
        await session.close().timeout(const Duration(seconds: 3));
        verify(client.close).called(1);
      },
    );
  });

  group('connectToHost agent forwarding', () {
    late AppDatabase db;

    SshAgentForwarding forwarding(int hostId) => SshAgentForwarding(
      hostId: hostId,
      hostLabel: 'destination',
      loadPolicy: () async => SshAgentForwardingPolicy.off,
      diagnostics: RecordingDiagnosticsLogger(),
    );

    setUp(() {
      db = AppDatabase.forTesting(NativeDatabase.memory());
    });

    tearDown(() => db.close());

    test(
      'connectToHost resolves forwarding for the destination only',
      () async {
        final encryption = SecretEncryptionService.forTesting();
        final hostRepository = HostRepository(db, encryption);
        final jumpId = await hostRepository.insert(
          HostsCompanion.insert(
            label: 'bastion',
            hostname: 'jump.example.com',
            username: 'dev',
            password: const Value('jump-secret'),
          ),
        );
        final hostId = await hostRepository.insert(
          HostsCompanion.insert(
            label: 'build box',
            hostname: 'build.example.com',
            username: 'dev',
            password: const Value('secret'),
            jumpHostId: Value(jumpId),
          ),
        );
        final resolvedHosts = <int>[];
        final hostForwarding = forwarding(hostId);
        final service = _CapturingSshService(
          hostRepository: hostRepository,
          keyRepository: KeyRepository(db, encryption),
          agentForwardingResolver: (host) async {
            resolvedHosts.add(host.id);
            return hostForwarding;
          },
        );

        await service.connectToHost(hostId);

        expect(resolvedHosts, [hostId]);
        expect(service.capturedConfig?.agentForwarding, same(hostForwarding));
        expect(service.capturedConfig?.jumpHost, isNotNull);
        expect(service.capturedConfig?.jumpHost?.agentForwarding, isNull);
      },
    );

    test(
      'connectToHost leaves forwarding off when the resolver says so',
      () async {
        final encryption = SecretEncryptionService.forTesting();
        final hostRepository = HostRepository(db, encryption);
        final hostId = await hostRepository.insert(
          HostsCompanion.insert(
            label: 'build box',
            hostname: 'build.example.com',
            username: 'dev',
            password: const Value('secret'),
          ),
        );
        final service = _CapturingSshService(
          hostRepository: hostRepository,
          keyRepository: KeyRepository(db, encryption),
          agentForwardingResolver: (_) async => null,
        );

        await service.connectToHost(hostId);

        expect(service.capturedConfig, isNotNull);
        expect(service.capturedConfig?.agentForwarding, isNull);
      },
    );

    test('a cancel lands while forwarding waits on the Pro check', () async {
      final encryption = SecretEncryptionService.forTesting();
      final hostRepository = HostRepository(db, encryption);
      final hostId = await hostRepository.insert(
        HostsCompanion.insert(
          label: 'build box',
          hostname: 'build.example.com',
          username: 'dev',
          password: const Value('secret'),
        ),
      );
      final service = _CapturingSshService(
        hostRepository: hostRepository,
        keyRepository: KeyRepository(db, encryption),
        agentForwardingResolver: (_) => Completer<SshAgentForwarding?>().future,
      );
      final token = SshConnectionCancellationToken();

      final result = service.connectToHost(hostId, cancellationToken: token);
      await pumpEventQueue();
      token.cancel();

      expect((await result).cancelled, isTrue);
      expect(service.capturedConfig, isNull);
    });

    test(
      'connect builds the destination client with the agent handler',
      () async {
        final knownHosts = KnownHostsRepository(db);
        final hostKey = _ed25519HostKeyBlob([1, 2, 3]);
        for (final hostname in ['destination', 'jump']) {
          await _seedTrustedHost(
            knownHosts,
            hostname: hostname,
            hostKeyBytes: hostKey,
          );
        }
        final endpoint = _FakeForwardHostKeySocket(hostKey);
        final plainClients = <String>[];
        SSHAgentHandler? servedHandler;
        MockSshClient? destinationClient;

        MockSshClient fakeClient(
          SSHSocket socket,
          SSHHostkeyVerifyHandler? onVerifyHostKey,
        ) {
          final client = MockSshClient();
          when(client.close).thenAnswer((_) async {});
          when(() => client.done).thenAnswer((_) => Completer<void>().future);
          when(() => client.forwardLocal('destination', 22))
              .thenAnswer((_) async => endpoint);
          when(() => client.authenticated).thenAnswer((_) async {
            final bytes = await (socket as HostKeySource).hostKeyBytes;
            await onVerifyHostKey!(
              'ssh-ed25519',
              _hostKeyCallbackFingerprint(bytes),
            );
          });
          return client;
        }

        final service = SshService(
          knownHostsRepository: knownHosts,
          socketConnector: (host, port, {timeout}) async =>
              _FakeHostKeySocket(hostKey),
          clientFactory:
              (
                socket, {
                required username,
                onVerifyHostKey,
                onPasswordRequest,
                onUserInfoRequest,
                identities,
                keepAliveInterval,
                requirePostQuantum = false,
              }) {
                plainClients.add(username);
                return fakeClient(socket, onVerifyHostKey);
              },
          agentForwardingClientFactory:
              (
                socket, {
                required username,
                required agentHandler,
                onVerifyHostKey,
                onPasswordRequest,
                onUserInfoRequest,
                identities,
                keepAliveInterval,
                requirePostQuantum = false,
              }) {
                servedHandler = agentHandler;
                return destinationClient = fakeClient(socket, onVerifyHostKey);
              },
        );
        final hostForwarding = forwarding(1);

        final result = await service.connect(
          SshConnectionConfig(
            hostname: 'destination',
            port: 22,
            username: 'dest-user',
            password: 'secret',
            agentForwarding: hostForwarding,
            jumpHost: const SshConnectionConfig(
              hostname: 'jump',
              port: 22,
              username: 'jump-user',
              password: 'secret',
            ),
          ),
        );

        expect(result.success, isTrue);
        expect(plainClients, ['jump-user']);
        expect(servedHandler, same(hostForwarding));
        expect(result.client, same(destinationClient));
        // Attached, so pending prompts end when this client closes.
        verify(() => destinationClient!.done).called(1);
        await result.closeAll();
      },
    );
  });

  group('allowInteractivePrompts', () {
    test('skips host key and interactive auth prompt handlers when false', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final knownHostsRepository = KnownHostsRepository(db);
      final unknownHostKey = _ed25519HostKeyBlob(List<int>.filled(32, 0x41));
      final trustedHostKey = _ed25519HostKeyBlob(List<int>.filled(32, 0x42));
      await _seedTrustedHost(
        knownHostsRepository,
        hostname: 'trusted.example.com',
        hostKeyBytes: trustedHostKey,
      );

      var hostKeyPrompts = 0;
      var authPrompts = 0;
      SSHPasswordRequestHandler? capturedPassword;
      SSHUserInfoRequestHandler? capturedUserInfo;

      final service = SshService(
        knownHostsRepository: knownHostsRepository,
        hostKeyPromptHandler: (_) async {
          hostKeyPrompts++;
          return HostKeyTrustDecision.trust;
        },
        interactiveAuthPromptHandler: (_) async {
          authPrompts++;
          return ['prompted-secret'];
        },
        socketConnector: (host, port, {timeout}) async => _FakeHostKeySocket(
          host == 'trusted.example.com' ? trustedHostKey : unknownHostKey,
        ),
        clientFactory:
            (
              socket, {
              required username,
              onVerifyHostKey,
              onPasswordRequest,
              onUserInfoRequest,
              identities,
              keepAliveInterval,
              requirePostQuantum = false,
            }) {
              capturedPassword = onPasswordRequest;
              capturedUserInfo = onUserInfoRequest;
              final client = MockSshClient();
              when(client.close).thenAnswer((_) async {});
              when(() => client.authenticated).thenAnswer((_) async {
                final bytes = await (socket as HostKeySource).hostKeyBytes;
                await onVerifyHostKey!(
                  'ssh-ed25519',
                  _hostKeyCallbackFingerprint(bytes),
                );
              });
              return client;
            },
      );

      // Unknown host fails without invoking hostKeyPromptHandler.
      final unknownResult = await service.connect(
        const SshConnectionConfig(
          hostname: 'unknown.example.com',
          port: 22,
          username: 'alice',
        ),
        cancellationToken: SshConnectionCancellationToken(
          allowInteractivePrompts: false,
        ),
      );
      expect(unknownResult.success, isFalse);
      expect(hostKeyPrompts, 0);

      // Trusted host without static password installs no interactive handlers.
      final noPasswordResult = await service.connect(
        const SshConnectionConfig(
          hostname: 'trusted.example.com',
          port: 22,
          username: 'alice',
        ),
        cancellationToken: SshConnectionCancellationToken(
          allowInteractivePrompts: false,
        ),
      );
      expect(noPasswordResult.success, isTrue);
      expect(capturedPassword, isNull);
      expect(capturedUserInfo, isNull);
      expect(authPrompts, 0);
      await noPasswordResult.closeAll();

      // Trusted host with static password still answers static password
      // requests without prompting interactively.
      final savedPasswordResult = await service.connect(
        const SshConnectionConfig(
          hostname: 'trusted.example.com',
          port: 22,
          username: 'alice',
          password: 'saved-password',
        ),
        cancellationToken: SshConnectionCancellationToken(
          allowInteractivePrompts: false,
        ),
      );
      expect(savedPasswordResult.success, isTrue);
      expect(capturedPassword?.call(), 'saved-password');
      expect(authPrompts, 0);
      await savedPasswordResult.closeAll();
    });

    test('connectToHost enforces expectedHostIdentity and marks auto-restored sessions', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final hostRepo = HostRepository(db, SecretEncryptionService.forTesting());
      final knownHostsRepository = KnownHostsRepository(db);
      final hostId = await hostRepo.insert(
        HostsCompanion.insert(
          label: 'Restorable',
          hostname: 'restore.example.com',
          username: 'alice',
        ),
      );
      final host = (await hostRepo.getById(hostId))!;
      final originalIdentity = computeOpenHostRestoreIdentity(host);
      final hostKey = _ed25519HostKeyBlob(List<int>.filled(32, 0x45));
      await _seedTrustedHost(
        knownHostsRepository,
        hostname: 'restore.example.com',
        hostKeyBytes: hostKey,
      );

      var socketConnects = 0;
      final service = SshService(
        hostRepository: hostRepo,
        knownHostsRepository: knownHostsRepository,
        socketConnector: (hostname, port, {timeout}) async {
          socketConnects++;
          return _FakeHostKeySocket(hostKey);
        },
        clientFactory:
            (
              socket, {
              required username,
              onVerifyHostKey,
              onPasswordRequest,
              onUserInfoRequest,
              identities,
              keepAliveInterval,
              requirePostQuantum = false,
            }) {
              final client = MockSshClient();
              when(client.close).thenAnswer((_) async {});
              when(() => client.authenticated).thenAnswer((_) async {
                final bytes = await (socket as HostKeySource).hostKeyBytes;
                await onVerifyHostKey!(
                  'ssh-ed25519',
                  _hostKeyCallbackFingerprint(bytes),
                );
              });
              return client;
            },
      );

      // Matching identity connects and stamps session metadata.
      final okResult = await service.connectToHost(
        hostId,
        cancellationToken: SshConnectionCancellationToken.forAutoRestore(
          expectedHostIdentity: originalIdentity,
        ),
      );
      expect(okResult.success, isTrue);
      expect(socketConnects, 1);
      final session = service.getSession(okResult.connectionId!)!;
      expect(session.isAutoRestored, isTrue);
      expect(session.connectedHostIdentity, originalIdentity);
      await service.disconnect(okResult.connectionId!);

      // Editing the host causes a mismatch before opening any socket.
      await hostRepo.update(host.copyWith(hostname: 'other.example.com'));
      final mismatchResult = await service.connectToHost(
        hostId,
        cancellationToken: SshConnectionCancellationToken.forAutoRestore(
          expectedHostIdentity: originalIdentity,
        ),
      );
      expect(mismatchResult.success, isFalse);
      expect(socketConnects, 1);
    });
  });
}

Future<Uint8List> _captureHostKeyFromHandshakeChunks(
  Iterable<Uint8List> chunks,
) {
  final capturingSocket = HostKeyCapturingSshSocket(
    _FiniteChunkSshSocket(chunks),
  );
  unawaited(capturingSocket.stream.drain<void>());
  return capturingSocket.hostKeyBytes;
}

class _FiniteChunkSshSocket implements SSHSocket {
  _FiniteChunkSshSocket(Iterable<Uint8List> chunks)
    : stream = Stream<Uint8List>.fromIterable(chunks);

  @override
  final Stream<Uint8List> stream;

  final _sinkController = StreamController<List<int>>();

  @override
  StreamSink<List<int>> get sink => _sinkController.sink;

  @override
  Future<void> close() => _sinkController.close();

  @override
  Future<void> flush() async {}

  @override
  Future<void> get done async {}

  @override
  void destroy() {}
}

Uint8List _ed25519HostKeyBlob(List<int> keyData) {
  final typeBytes = utf8.encode('ssh-ed25519');
  final writer = BytesBuilder(copy: false)
    ..add(_uint32(typeBytes.length))
    ..add(typeBytes)
    ..add(_uint32(keyData.length))
    ..add(keyData);
  return writer.takeBytes();
}

Uint8List _hostKeyCallbackFingerprint(List<int> hostKeyBytes) =>
    Uint8List.fromList(utf8.encode(formatSshHostKeyFingerprint(hostKeyBytes)));

Future<void> _seedTrustedHost(
  KnownHostsRepository repository, {
  required String hostname,
  required Uint8List hostKeyBytes,
  int port = 22,
}) async {
  final trusted = VerifiedHostKey(
    hostname: hostname,
    port: port,
    keyType: 'ssh-ed25519',
    hostKeyBytes: hostKeyBytes,
  );
  await repository.upsertTrustedHost(
    hostname: trusted.hostname,
    port: trusted.port,
    keyType: trusted.trustedKeyType,
    fingerprint: trusted.fingerprint,
    encodedHostKey: trusted.encodedHostKey,
    resetFirstSeen: true,
  );
}

Uint8List _uint32(int value) => Uint8List.fromList([
  (value >> 24) & 0xFF,
  (value >> 16) & 0xFF,
  (value >> 8) & 0xFF,
  value & 0xFF,
]);

Uint8List _sshString(List<int> value) {
  final writer = BytesBuilder(copy: false)
    ..add(_uint32(value.length))
    ..add(value);
  return writer.takeBytes();
}

Uint8List _sshMessageWithHostKey(int messageId, Uint8List hostKey) {
  final writer = BytesBuilder(copy: false)
    ..add([messageId])
    ..add(_sshString(hostKey))
    ..add(_sshString(const <int>[0, 1, 2, 3]))
    ..add(_sshString(const <int>[4, 5, 6, 7]));
  return writer.takeBytes();
}

Uint8List _sshBinaryPacket(Uint8List payload) {
  const paddingLength = 4;
  final writer = BytesBuilder(copy: false)
    ..add(_uint32(payload.length + paddingLength + 1))
    ..add([paddingLength])
    ..add(payload)
    ..add(const <int>[0, 0, 0, 0]);
  return writer.takeBytes();
}

Uint8List _oversizedPacketHeader() =>
    Uint8List.fromList([0x00, 0x04, 0x00, 0x01, 0x04]);

Answer<Future<SSHForwardChannel>> _returnTargetSocket(
  SSHForwardChannel socket,
) =>
    (_) async => socket;

class _RecordingAppReviewPromptService implements AppReviewPromptService {
  int recordedConnections = 0;

  @override
  Future<void> recordSuccessfulConnection() async {
    recordedConnections += 1;
  }

  @override
  bool isQualifyingConnectedTime(Duration connectedTime) => false;

  @override
  Future<bool> maybeRequestReview() async => false;
}
