import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/domain/models/monkeymux_acp_bridge.dart';
import 'package:monkeyssh/domain/services/acp_bridge_connector.dart';
import 'package:monkeyssh/domain/services/diagnostics_log_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_acp_bridge_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_installer_service.dart';
import 'package:monkeyssh/domain/services/remote_file_service.dart';
import 'package:monkeyssh/domain/services/ssh_exec_queue.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';

import '../helpers/acp_test_fakes.dart';
import '../helpers/mock_ssh_exec_session.dart';

/// One connection of the app to a bridge, for tests of the app's own transport.
///
/// `registerFallbackValue(Uint8List(0))` has to run first.
class FakeAcpBridgeChannel {
  /// Creates a connection that hands every frame of the app to [onFrame].
  FakeAcpBridgeChannel(
    this.bridgeId,
    void Function(FakeAcpBridgeChannel channel, Map<String, Object?> frame)
    onFrame,
  ) {
    when(() => session.done).thenAnswer((_) => _done.future);
    when(() => session.stdout).thenAnswer((_) => _stdout.stream);
    when(() => session.stderr).thenAnswer((_) => const Stream.empty());
    when(() => session.write(any())).thenAnswer((invocation) {
      final bytes = invocation.positionalArguments.single as Uint8List;
      for (final line in const LineSplitter().convert(utf8.decode(bytes))) {
        onFrame(this, jsonDecode(line) as Map<String, Object?>);
      }
    });
    when(session.close).thenAnswer((_) => drop());
  }

  /// The bridge at the other end.
  final String bridgeId;

  /// What the app has of the connection.
  final session = MockSessionWithChannel();
  final _done = Completer<void>();
  final _stdout = StreamController<Uint8List>();

  /// Whether the connection is up.
  bool get isOpen => !_done.isCompleted;

  /// Sends the app a frame.
  void send(Map<String, Object?> frame) {
    if (!isOpen) return;
    _stdout.add(
      utf8.encode(
        '${jsonEncode({'version': 1, 'bridgeId': bridgeId, ...frame})}\n',
      ),
    );
  }

  /// Ends the connection.
  void drop() {
    if (!isOpen) return;
    _done.complete();
    unawaited(_stdout.close());
  }
}

/// A connector that attaches with the app's own transport, over what [client]
/// opens.
class RealTransportAcpBridgeConnector extends FakeAcpBridgeConnector {
  /// Creates a connector. [startsBridge] returns the ID of a new bridge.
  RealTransportAcpBridgeConnector({
    required SSHClient client,
    required DiagnosticsLogger diagnostics,
    String Function()? startsBridge,
    super.metadataBuilder,
  }) : _startsBridge = startsBridge {
    final session = SshSession(
      connectionId: 1,
      hostId: 1,
      client: client,
      config: const SshConnectionConfig(
        hostname: 'example.com',
        port: 22,
        username: 'demo',
      ),
    );
    _real = MonkeyMuxAcpBridgeConnector(
      bridgeService: MonkeyMuxAcpBridgeService(
        installer: _Installer(),
        diagnostics: diagnostics,
      ),
      sessionResolver: (_) async => session,
    );
  }

  final String Function()? _startsBridge;
  late final MonkeyMuxAcpBridgeConnector _real;

  @override
  Future<MonkeyMuxAcpBridgeStartResult> startBridge({
    required int hostId,
    required String providerId,
    required String providerLabel,
    required List<String> launchArgv,
    required String cwd,
    AcpWindowOrigin? origin,
    MonkeyMuxInstallConfirmation? confirmInstall,
    String? resumeSessionId,
    bool Function()? cancelled,
  }) async {
    final bridgeId = _startsBridge!();
    availableBridges.add(bridgeId);
    return MonkeyMuxAcpBridgeStartResult(bridgeId: bridgeId);
  }

  @override
  AcpBridgeSession connect({
    required int hostId,
    required String bridgeId,
    required String providerId,
    int lastAcknowledgedSequence = 0,
    bool takeOver = false,
  }) => _real.connect(
    hostId: hostId,
    bridgeId: bridgeId,
    providerId: providerId,
    lastAcknowledgedSequence: lastAcknowledgedSequence,
    takeOver: takeOver,
  );
}

class _Installer extends MonkeyMuxInstallerService {
  _Installer()
    : super(
        manifestFuture: Future.value(
          const MonkeyMuxManifest(version: 'test', entries: []),
        ),
        remoteFileService: const RemoteFileService(),
      );

  @override
  Future<MonkeyMuxInstallation> ensureInstalled(
    SshSession session, {
    SshExecPriority priority = SshExecPriority.low,
    MonkeyMuxInstallConfirmation? confirmInstall,
    MonkeyMuxInstallation? Function()? reuseInstallation,
  }) async => const MonkeyMuxInstallation(
    executablePath: '/helper',
    platform: 'linux-amd64',
    version: 'test',
  );
}
