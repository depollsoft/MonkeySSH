// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/models/acp_authentication.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/monkeymux_acp_bridge.dart';
import 'package:monkeyssh/domain/services/acp_auth_browser_service.dart';
import 'package:monkeyssh/domain/services/acp_bridge_connector.dart';
import 'package:monkeyssh/domain/services/acp_client.dart';
import 'package:monkeyssh/domain/services/acp_json_rpc_connection.dart';
import 'package:monkeyssh/domain/services/acp_recent_sessions_service.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/acp_transport.dart';
import 'package:monkeyssh/domain/services/monkeymux_installer_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:url_launcher/url_launcher.dart';

final class _FakeForwardChannel implements AcpAuthForwardChannel {
  final _incoming = StreamController<List<int>>();
  final List<List<int>> sent = <List<int>>[];
  bool closed = false;

  @override
  Stream<List<int>> get stream => _incoming.stream;

  @override
  void add(List<int> data) {
    sent.add(List<int>.of(data));
    // Echo an HTTP response back to the local browser callback socket.
    _incoming.add(
      utf8.encode('HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok'),
    );
    unawaited(_incoming.close());
  }

  @override
  Future<void> close() async {
    closed = true;
    if (!_incoming.isClosed) await _incoming.close();
  }
}

final class _InMemoryTransport implements AcpTransport {
  final _incoming = StreamController<List<int>>();
  late void Function(Map<String, Object?> request) onSend;

  @override
  Stream<List<int>> get incoming => _incoming.stream;

  void receive(Map<String, Object?> message) {
    if (!_incoming.isClosed) {
      _incoming.add(utf8.encode('${jsonEncode(message)}\n'));
    }
  }

  @override
  Future<void> write(List<int> bytes) async {
    final lines = utf8.decode(bytes).split('\n');
    for (final line in lines) {
      if (line.trim().isEmpty) continue;
      onSend(jsonDecode(line) as Map<String, Object?>);
    }
  }

  @override
  Future<void> close() async {
    if (!_incoming.isClosed) await _incoming.close();
  }
}

final class _AuthTestConnector implements AcpBridgeConnector {
  _AuthTestConnector({required this.onRequest, required this.authBrowserUrls});

  final void Function(_InMemoryTransport transport, Map<String, Object?> msg)
  onRequest;
  final StreamController<Uri> authBrowserUrls;
  final _stateController =
      StreamController<MonkeyMuxAcpTransportState>.broadcast();
  final _errorController =
      StreamController<MonkeyMuxAcpBridgeException>.broadcast();

  static const _bridgeId = '0123456789abcdef0123456789abcdef';

  @override
  Future<MonkeyMuxAcpBridgeStartResult> startBridge({
    required int hostId,
    required String providerId,
    required String providerLabel,
    required List<String> launchArgv,
    required String cwd,
    MonkeyMuxInstallConfirmation? confirmInstall,
  }) async => const MonkeyMuxAcpBridgeStartResult(bridgeId: _bridgeId);

  @override
  Future<List<MonkeyMuxAcpBridgeMetadata>> listBridges(
    int hostId, {
    MonkeyMuxInstallConfirmation? confirmInstall,
  }) async => const [];

  @override
  Future<String> resolveWorkingDirectory(
    int hostId,
    String cwd, {
    bool trustAbsolute = false,
  }) async => cwd;

  @override
  Future<MonkeyMuxAcpBridgeMetadata> bridgeStatus(
    int hostId,
    String bridgeId,
  ) async => throw UnimplementedError();

  @override
  Future<void> stopBridge(int hostId, String bridgeId) async {}

  @override
  AcpBridgeSession connect({
    required int hostId,
    required String bridgeId,
    required String providerId,
    int lastAcknowledgedSequence = 0,
    bool takeOver = false,
  }) {
    final transport = _InMemoryTransport();
    transport.onSend = (msg) => onRequest(transport, msg);
    final connection = AcpJsonRpcConnection(transport: transport);
    final client = AcpClient(connection);
    return AcpBridgeSession(
      client: client,
      readStatus: () => bridgeStatus(hostId, bridgeId),
      transportStates: _stateController.stream,
      transportErrors: _errorController.stream,
      authBrowserUrls: authBrowserUrls.stream,
      onClose: () async {
        await client.close();
      },
    );
  }

  @override
  Future<AcpHostCapabilityBinding?> resolveCapabilityBinding(
    int hostId,
  ) async => null;

  Future<void> dispose() async {
    await _stateController.close();
    await _errorController.close();
  }
}

void main() {
  group('parseSafeAcpAuthUri', () {
    test('accepts clean http and https URLs', () {
      expect(
        parseSafeAcpAuthUri(
          'https://accounts.x.ai/oauth2/device?user_code=ABCD-1234',
        )?.host,
        'accounts.x.ai',
      );
      expect(
        parseSafeAcpAuthUri('http://127.0.0.1:1455/callback?code=ok')?.port,
        1455,
      );
    });

    test(
      'rejects unsafe schemes, userinfo, control chars, and oversized URLs',
      () {
        for (final raw in [
          '',
          '   ',
          'file:///etc/passwd',
          'javascript:alert(1)',
          'https://user:pass@example.com/login',
          'https://example.com/bad url',
          'https://example.com/bad\nurl',
          'https://example.com/${'a' * acpAuthMaxUrlLength}',
        ]) {
          expect(parseSafeAcpAuthUri(raw), isNull, reason: raw);
        }
      },
    );
  });

  group('extractAcpAuthLoopbackTargets', () {
    test(
      'extracts nested redirect_uri loopback endpoints and deduplicates',
      () {
        final uri = Uri.parse(
          'https://auth.openai.com/oauth/authorize'
          '?redirect_uri=http%3A%2F%2F127.0.0.1%3A1455%2Fauth%2Fcallback'
          '&fallback=http%3A%2F%2Flocalhost%3A58367%2Fcb'
          '&dup=http%3A%2F%2F127.0.0.1%3A1455%2Fother'
          '&remote=https%3A%2F%2Fexample.com%3A8443%2Fcb',
        );
        final targets = extractAcpAuthLoopbackTargets(uri);
        expect(targets, const [
          AcpAuthLoopbackTarget(
            host: '127.0.0.1',
            port: 1455,
            isLocalhostName: false,
            isIpv6: false,
          ),
          AcpAuthLoopbackTarget(
            host: 'localhost',
            port: 58367,
            isLocalhostName: true,
            isIpv6: false,
          ),
        ]);
      },
    );

    test('ignores non-loopback or portless URLs', () {
      expect(
        extractAcpAuthLoopbackTargets(
          Uri.parse('https://accounts.x.ai/oauth2/device?user_code=ABCD-1234'),
        ),
        isEmpty,
      );
      expect(
        extractAcpAuthLoopbackTargets(
          Uri.parse(
            'https://example.com?redirect_uri=http%3A%2F%2Flocalhost%2Fcb',
          ),
        ),
        isEmpty,
      );
    });
  });

  group('AcpAuthBrowserSession', () {
    test('forwards loopback callback ports over SSH and uses in-app browser on iOS', () async {
      // Reserve a free local port then release it for the session to bind.
      final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final callbackPort = probe.port;
      await probe.close();

      final channels = <_FakeForwardChannel>[];
      final launched = <(Uri, LaunchMode)>[];
      var closedInApp = false;

      final session = AcpAuthBrowserSession(
        remoteConnector: (remoteHost, remotePort) async {
          expect(remoteHost, '127.0.0.1');
          expect(remotePort, callbackPort);
          final channel = _FakeForwardChannel();
          channels.add(channel);
          return channel;
        },
        urlLauncher: (uri, {required mode}) async {
          launched.add((uri, mode));
          return true;
        },
        closeInAppBrowser: () async => closedInApp = true,
        platform: TargetPlatform.iOS,
      );

      final authUri = Uri.parse(
        'https://auth.x.ai/oauth2/authorize'
        '?redirect_uri=http%3A%2F%2F127.0.0.1%3A$callbackPort%2Fcallback',
      );
      final result = await session.openUrl(authUri);
      expect(result.launched, isTrue);
      expect(result.hasLoopbackTarget, isTrue);
      expect(result.loopbackForwarded, isTrue);
      expect(result.loopbackBindFailed, isFalse);
      expect(result.usedInAppBrowser, isTrue);
      expect(launched, [(authUri, LaunchMode.inAppBrowserView)]);

      // Simulate the device browser hitting the loopback callback URL.
      final socket = await Socket.connect(
        InternetAddress.loopbackIPv4,
        callbackPort,
      );
      socket.write(
        'GET /callback?code=abc HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n',
      );
      await socket.flush();
      final response = await utf8.decoder.bind(socket).join();
      expect(response, contains('200 OK'));
      expect(channels, hasLength(1));
      expect(utf8.decode(channels.single.sent.single), contains('code=abc'));

      await session.close();
      expect(closedInApp, isTrue);
      expect(session.hasActiveLoopbackForward, isFalse);
    });

    test(
      'uses external browser when URL has no loopback callback port',
      () async {
        final launched = <(Uri, LaunchMode)>[];
        final session = AcpAuthBrowserSession(
          urlLauncher: (uri, {required mode}) async {
            launched.add((uri, mode));
            return true;
          },
          platform: TargetPlatform.iOS,
        );
        addTearDown(session.close);

        final deviceUri = Uri.parse(
          'https://accounts.x.ai/oauth2/device?user_code=RPV5-4F99',
        );
        final result = await session.openUrl(deviceUri);
        expect(result.launched, isTrue);
        expect(result.hasLoopbackTarget, isFalse);
        expect(result.loopbackForwarded, isFalse);
        expect(result.usedInAppBrowser, isFalse);
        expect(launched, [(deviceUri, LaunchMode.externalApplication)]);
      },
    );

    test('reports bind failure gracefully without crashing', () async {
      final launched = <Uri>[];
      final session = AcpAuthBrowserSession(
        remoteConnector: (_, _) async => _FakeForwardChannel(),
        bindServerSocket: (_, _, {v6Only = false}) =>
            Future<ServerSocket>.error(const SocketException('in use')),
        urlLauncher: (uri, {required mode}) async {
          launched.add(uri);
          return true;
        },
        platform: TargetPlatform.macOS,
      );
      addTearDown(session.close);

      final authUri = Uri.parse(
        'https://auth.example.com/authorize?redirect_uri=http%3A%2F%2F127.0.0.1%3A1455%2Fcb',
      );
      final result = await session.openUrl(authUri);
      expect(result.launched, isTrue);
      expect(result.hasLoopbackTarget, isTrue);
      expect(result.loopbackForwarded, isFalse);
      expect(result.loopbackBindFailed, isTrue);
      expect(launched, [authUri]);
    });
  });

  group('AcpSessionManager device browser redirection', () {
    test('opens intercepted open_url frames on device and closes session on completion', () async {
      final authUrls = StreamController<Uri>.broadcast();
      final authCompleter = Completer<void>();
      final launched = <Uri>[];
      var closedInApp = false;
      final connector = _AuthTestConnector(
        authBrowserUrls: authUrls,
        onRequest: (transport, msg) {
          final id = msg['id'];
          final method = msg['method'];
          if (method == 'initialize') {
            transport.receive({
              'jsonrpc': '2.0',
              'id': id,
              'result': {
                'protocolVersion': 1,
                'authMethods': [
                  {'id': 'oauth', 'name': 'OAuth'},
                ],
              },
            });
          } else if (method == 'session/new') {
            transport.receive({
              'jsonrpc': '2.0',
              'id': id,
              'error': {'code': -32000, 'message': 'Auth required'},
            });
          } else if (method == 'authenticate') {
            authUrls.add(
              Uri.parse(
                'https://accounts.example.com/device?user_code=ZXCV-1234',
              ),
            );
            unawaited(
              authCompleter.future.then((_) {
                transport.receive({
                  'jsonrpc': '2.0',
                  'id': id,
                  'result': const <String, Object?>{},
                });
              }),
            );
          }
        },
      );
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final recent = AcpRecentSessionsService(SettingsService(db));
      final manager = AcpSessionManager(
        connector: connector,
        recentSessions: recent,
        isProUnlocked: () => true,
        authBrowserSessionFactory: (_) => AcpAuthBrowserSession(
          urlLauncher: (uri, {required mode}) async {
            launched.add(uri);
            return true;
          },
          closeInAppBrowser: () async => closedInApp = true,
          platform: TargetPlatform.macOS,
        ),
      );
      addTearDown(() async {
        await manager.dispose();
        recent.dispose();
        await db.close();
        await connector.dispose();
        await authUrls.close();
      });

      final reported = <AcpAuthBrowserLaunch>[];
      final startFuture = manager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.copilotCli,
        cwd: '/repo',
        chooseAuthentication: (request) async {
          final err = await request.authenticate(
            request.methods.single,
            onBrowserLaunch: (launch) {
              reported.add(launch);
              if (!authCompleter.isCompleted) authCompleter.complete();
            },
          );
          expect(err, isNull);
          return const AcpAuthenticationCompleted();
        },
      );
      await startFuture;

      expect(launched, [
        Uri.parse('https://accounts.example.com/device?user_code=ZXCV-1234'),
      ]);
      expect(reported, hasLength(1));
      expect(reported.single.userCode, 'ZXCV-1234');
      expect(closedInApp, isFalse);
    });

    test(
      'polls Grok _x.ai/auth/get_url during authenticate and deduplicates',
      () async {
        final authUrls = StreamController<Uri>.broadcast();
        final authCompleter = Completer<void>();
        final launched = <Uri>[];
        var getUrlCalls = 0;
        const grokUrl =
            'https://accounts.x.ai/oauth2/device?user_code=GROK-9876';

        final connector = _AuthTestConnector(
          authBrowserUrls: authUrls,
          onRequest: (transport, msg) {
            final id = msg['id'];
            final method = msg['method'];
            if (method == 'initialize') {
              transport.receive({
                'jsonrpc': '2.0',
                'id': id,
                'result': {
                  'protocolVersion': 1,
                  'authMethods': [
                    {'id': 'grok.com', 'name': 'Grok'},
                  ],
                },
              });
            } else if (method == 'session/new') {
              transport.receive({
                'jsonrpc': '2.0',
                'id': id,
                'error': {'code': -32000, 'message': 'Auth required'},
              });
            } else if (method == 'authenticate') {
              unawaited(
                authCompleter.future.then((_) {
                  transport.receive({
                    'jsonrpc': '2.0',
                    'id': id,
                    'result': const <String, Object?>{},
                  });
                }),
              );
            } else if (method == '_x.ai/auth/get_url') {
              getUrlCalls++;
              transport.receive({
                'jsonrpc': '2.0',
                'id': id,
                'result': {
                  'auth_url': grokUrl,
                  'short_code': 'GROK-9876',
                  'mode': 'device',
                },
              });
            }
          },
        );
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        final recent = AcpRecentSessionsService(SettingsService(db));
        final manager = AcpSessionManager(
          connector: connector,
          recentSessions: recent,
          isProUnlocked: () => true,
          authBrowserSessionFactory: (_) => AcpAuthBrowserSession(
            urlLauncher: (uri, {required mode}) async {
              launched.add(uri);
              return true;
            },
            platform: TargetPlatform.iOS,
          ),
        );
        addTearDown(() async {
          await manager.dispose();
          recent.dispose();
          await db.close();
          await connector.dispose();
          await authUrls.close();
        });

        final reported = <AcpAuthBrowserLaunch>[];
        await manager.startNewSession(
          hostId: 1,
          providerId: AcpBuiltinProviderIds.grokBuild,
          cwd: '/repo',
          chooseAuthentication: (request) async {
            final err = await request.authenticate(
              request.methods.single,
              onBrowserLaunch: (launch) {
                reported.add(launch);
                // Also emit the exact same URL over open_url to verify dedup.
                authUrls.add(Uri.parse(grokUrl));
                if (!authCompleter.isCompleted) authCompleter.complete();
              },
            );
            expect(err, isNull);
            return const AcpAuthenticationCompleted();
          },
        );

        expect(getUrlCalls, 1);
        expect(launched, [Uri.parse(grokUrl)]);
        expect(reported, hasLength(1));
        expect(reported.single.userCode, 'GROK-9876');
      },
    );
  });
}
