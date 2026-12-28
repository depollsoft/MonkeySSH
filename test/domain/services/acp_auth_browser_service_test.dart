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
  _FakeForwardChannel({this.autoRespond = true, this.onCloseWrite});

  final bool autoRespond;
  final void Function(_FakeForwardChannel channel)? onCloseWrite;
  final _incoming = StreamController<List<int>>();
  final List<List<int>> sent = <List<int>>[];
  bool writeClosed = false;
  bool destroyed = false;

  @override
  Stream<List<int>> get stream => _incoming.stream;

  void emitRemote(List<int> data) {
    if (!_incoming.isClosed) _incoming.add(data);
  }

  Future<void> finishRemote() async {
    if (!_incoming.isClosed) await _incoming.close();
  }

  @override
  void add(List<int> data) {
    sent.add(List<int>.of(data));
    if (autoRespond) {
      // Echo an HTTP response back to the local browser callback socket.
      emitRemote(utf8.encode('HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok'));
      unawaited(finishRemote());
    }
  }

  @override
  Future<void> closeWrite() async {
    writeClosed = true;
    onCloseWrite?.call(this);
  }

  @override
  void destroy() {
    destroyed = true;
    if (!_incoming.isClosed) unawaited(_incoming.close());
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
  _AuthTestConnector({
    required this.onRequest,
    required this.authBrowserUrls,
    this.supportsPrivateAuthUrlPolling = true,
  });

  final void Function(_InMemoryTransport transport, Map<String, Object?> msg)
  onRequest;
  final StreamController<Uri> authBrowserUrls;
  final bool supportsPrivateAuthUrlPolling;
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
    AcpWindowOrigin? origin,
    MonkeyMuxInstallConfirmation? confirmInstall,
    String? resumeSessionId,
    bool Function()? cancelled,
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
  Future<void> stopBridge(
    int hostId,
    String bridgeId, {
    bool waitForExit = false,
    bool Function()? cancelled,
  }) async {}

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
      supportsPrivateAuthUrlPolling: () => supportsPrivateAuthUrlPolling,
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

      // The browser hangs up, so close() has no relay left to drain.
      await socket.close();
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

    test(
      'preserves response direction across a local write-side TCP half-close',
      () async {
        final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        final callbackPort = probe.port;
        await probe.close();

        late _FakeForwardChannel channel;
        final session = AcpAuthBrowserSession(
          remoteConnector: (_, _) async => channel = _FakeForwardChannel(
            autoRespond: false,
            onCloseWrite: (ch) {
              // Reply only AFTER observing local write-side EOF.
              unawaited(
                Future<void>.delayed(const Duration(milliseconds: 30)).then((
                  _,
                ) async {
                  ch.emitRemote(
                    utf8.encode(
                      'HTTP/1.1 200 OK\r\nContent-Length: 10\r\n\r\nhalf-close',
                    ),
                  );
                  await ch.finishRemote();
                }),
              );
            },
          ),
          urlLauncher: (_, {required mode}) async => true,
          platform: TargetPlatform.macOS,
        );
        addTearDown(session.close);

        final authUri = Uri.parse(
          'https://auth.example.com/authorize'
          '?redirect_uri=http%3A%2F%2F127.0.0.1%3A$callbackPort%2Fcb',
        );
        expect((await session.openUrl(authUri)).loopbackForwarded, isTrue);

        final socket = await Socket.connect(
          InternetAddress.loopbackIPv4,
          callbackPort,
        );
        final responseFuture = utf8.decoder.bind(socket).join();
        socket.write('GET /cb?code=half HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n');
        await socket.flush();
        // Half-close write side before the remote OAuth listener replies.
        await socket.close();

        final response = await responseFuture;
        expect(response, contains('200 OK'));
        expect(response, contains('half-close'));
        expect(channel.writeClosed, isTrue);
        await session.close();
        expect(channel.destroyed, isTrue);
      },
    );

    test('force-destroys stalled remote SSH forward channels when close drains out', () async {
      final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final callbackPort = probe.port;
      await probe.close();

      final connected = Completer<_FakeForwardChannel>();
      final session = AcpAuthBrowserSession(
        remoteConnector: (_, _) async {
          final channel = _FakeForwardChannel(autoRespond: false);
          connected.complete(channel);
          return channel;
        },
        urlLauncher: (_, {required mode}) async => true,
        platform: TargetPlatform.macOS,
      );

      final authUri = Uri.parse(
        'https://auth.example.com/authorize'
        '?redirect_uri=http%3A%2F%2F127.0.0.1%3A$callbackPort%2Fcb',
      );
      expect((await session.openUrl(authUri)).loopbackForwarded, isTrue);

      final socket = await Socket.connect(
        InternetAddress.loopbackIPv4,
        callbackPort,
      );
      addTearDown(socket.destroy);
      socket.write('GET /cb?code=stalled HTTP/1.1\r\n\r\n');
      await socket.flush();

      final channel = await connected.future;
      expect(channel.destroyed, isFalse);

      // Close with a short drain while the remote peer never replies or closes.
      await session
          .close(drain: const Duration(milliseconds: 40))
          .timeout(const Duration(seconds: 2));
      expect(channel.destroyed, isTrue);
    });

    test('revoked share opens no browser after loopback setup', () async {
      final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = probe.port;
      await probe.close();
      final session = AcpAuthBrowserSession(
        remoteConnector: (_, _) async => _FakeForwardChannel(),
        urlLauncher: (_, {required mode}) =>
            fail('Revocation preceded browser launch'),
        platform: TargetPlatform.iOS,
      );
      addTearDown(session.close);
      var revoked = false;
      final pending = session.openUrl(
        Uri.parse(
          'https://auth.example.com/?redirect_uri=http://127.0.0.1:$port/cb',
        ),
        cancelled: () => revoked,
      );
      revoked = true;
      expect((await pending).launched, isFalse);
    });

    test('dismisses late-opened in-app browser and suppresses external fallback after close', () async {
      final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final callbackPort = probe.port;
      await probe.close();

      final launchCompleter = Completer<bool>();
      final modes = <LaunchMode>[];
      var dismissCount = 0;
      final session = AcpAuthBrowserSession(
        remoteConnector: (_, _) async => _FakeForwardChannel(),
        urlLauncher: (_, {required mode}) {
          modes.add(mode);
          return launchCompleter.future;
        },
        closeInAppBrowser: () async => dismissCount++,
        platform: TargetPlatform.iOS,
      );

      final authUri = Uri.parse(
        'https://auth.example.com/authorize'
        '?redirect_uri=http%3A%2F%2F127.0.0.1%3A$callbackPort%2Fcb',
      );
      final openFuture = session.openUrl(authUri);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(modes, [LaunchMode.inAppBrowserView]);

      // Session closes before the in-app browser launch resolves.
      await session.close();
      expect(dismissCount, 0);

      launchCompleter.complete(true);
      final result = await openFuture;
      expect(result.launched, isFalse);
      expect(result.usedInAppBrowser, isFalse);
      expect(dismissCount, 1);
      expect(modes, [LaunchMode.inAppBrowserView]);

      // Also verify a failed late in-app launch does not fall back to external.
      final probe2 = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final callbackPort2 = probe2.port;
      await probe2.close();
      final launchCompleter2 = Completer<bool>();
      final modes2 = <LaunchMode>[];
      var dismissCount2 = 0;
      final session2 = AcpAuthBrowserSession(
        remoteConnector: (_, _) async => _FakeForwardChannel(),
        urlLauncher: (_, {required mode}) {
          modes2.add(mode);
          return launchCompleter2.future;
        },
        closeInAppBrowser: () async => dismissCount2++,
        platform: TargetPlatform.iOS,
      );
      final openFuture2 = session2.openUrl(
        Uri.parse(
          'https://auth.example.com/authorize'
          '?redirect_uri=http%3A%2F%2F127.0.0.1%3A$callbackPort2%2Fcb',
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      await session2.close();
      launchCompleter2.complete(false);
      final result2 = await openFuture2;
      expect(result2.launched, isFalse);
      expect(dismissCount2, 0);
      expect(modes2, [LaunchMode.inAppBrowserView]);
    });

    test('coalesces concurrent localhost loopback bindings and closes every listener', () async {
      final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final callbackPort = probe.port;
      await probe.close();

      final bindCalls = <(InternetAddress, int, bool)>[];
      final boundServers = <ServerSocket>[];
      final firstBindStarted = Completer<void>();
      final allowSecondBind = Completer<void>();

      final session = AcpAuthBrowserSession(
        remoteConnector: (_, _) async => _FakeForwardChannel(),
        bindServerSocket: (address, port, {bool v6Only = false}) async {
          bindCalls.add((address, port, v6Only));
          if (address == InternetAddress.loopbackIPv4) {
            if (!firstBindStarted.isCompleted) firstBindStarted.complete();
            await allowSecondBind.future;
          }
          final server = await ServerSocket.bind(address, port, v6Only: v6Only);
          boundServers.add(server);
          return server;
        },
        urlLauncher: (_, {required mode}) async => true,
        platform: TargetPlatform.macOS,
      );

      final firstUri = Uri.parse(
        'https://auth.example.com/authorize?step=1'
        '&redirect_uri=http%3A%2F%2Flocalhost%3A$callbackPort%2Fcb',
      );
      final secondUri = Uri.parse(
        'https://auth.example.com/authorize?step=2'
        '&redirect_uri=http%3A%2F%2Flocalhost%3A$callbackPort%2Fcb',
      );

      final firstOpen = session.openUrl(firstUri);
      await firstBindStarted.future;
      final secondOpen = session.openUrl(secondUri);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      allowSecondBind.complete();

      final results = await Future.wait([firstOpen, secondOpen]);
      expect(results[0].loopbackForwarded, isTrue);
      expect(results[1].loopbackForwarded, isTrue);
      // Only one bind pass (IPv4 + IPv6) should have run across both calls.
      expect(
        bindCalls.where((call) => call.$1 == InternetAddress.loopbackIPv4),
        hasLength(1),
      );
      expect(
        bindCalls.where((call) => call.$1 == InternetAddress.loopbackIPv6),
        hasLength(1),
      );
      expect(boundServers, isNotEmpty);

      await session.close();
      expect(session.hasActiveLoopbackForward, isFalse);

      // Every bound address family must have been closed and released.
      for (final server in boundServers) {
        final rebound = await ServerSocket.bind(
          server.address,
          callbackPort,
          v6Only: server.address.type == InternetAddressType.IPv6,
        );
        await rebound.close();
      }
    });

    test('reports port conflict and releases partial listener when one localhost family is occupied', () async {
      final eaddrinuse = Platform.isWindows
          ? 10048
          : (Platform.isMacOS || Platform.isIOS ? 48 : 98);

      final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final callbackPort = probe.port;
      await probe.close();

      var simulateV6Conflict = true;
      final session = AcpAuthBrowserSession(
        remoteConnector: (_, _) async => _FakeForwardChannel(),
        bindServerSocket: (address, port, {bool v6Only = false}) async {
          if (simulateV6Conflict && address == InternetAddress.loopbackIPv6) {
            throw SocketException(
              'Address already in use',
              osError: OSError('Address already in use', eaddrinuse),
            );
          }
          return ServerSocket.bind(address, port, v6Only: v6Only);
        },
        urlLauncher: (_, {required mode}) async => true,
        platform: TargetPlatform.iOS,
      );
      addTearDown(session.close);

      final authUri = Uri.parse(
        'https://auth.example.com/authorize'
        '?redirect_uri=http%3A%2F%2Flocalhost%3A$callbackPort%2Fcb',
      );
      final conflictResult = await session.openUrl(authUri);
      expect(conflictResult.launched, isTrue);
      expect(conflictResult.hasLoopbackTarget, isTrue);
      expect(conflictResult.loopbackForwarded, isFalse);
      expect(conflictResult.loopbackBindFailed, isTrue);
      expect(conflictResult.usedInAppBrowser, isFalse);
      expect(session.hasActiveLoopbackForward, isFalse);

      // The partially bound IPv4 listener must have been released so the
      // port is not left occupied and retrying after freeing IPv6 succeeds.
      final probeAgain = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        callbackPort,
      );
      await probeAgain.close();

      simulateV6Conflict = false;
      final retryResult = await session.openUrl(authUri);
      expect(retryResult.launched, isTrue);
      expect(retryResult.loopbackForwarded, isTrue);
      expect(retryResult.loopbackBindFailed, isFalse);
      expect(session.hasActiveLoopbackForward, isTrue);
    });

    test('reports port conflict when IPv4 is occupied on localhost without binding IPv6', () async {
      final ipv4Blocker = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(ipv4Blocker.close);
      final callbackPort = ipv4Blocker.port;

      final attemptedAddresses = <InternetAddress>[];
      final session = AcpAuthBrowserSession(
        remoteConnector: (_, _) async => _FakeForwardChannel(),
        bindServerSocket: (address, port, {bool v6Only = false}) {
          attemptedAddresses.add(address);
          return ServerSocket.bind(address, port, v6Only: v6Only);
        },
        urlLauncher: (_, {required mode}) async => true,
        platform: TargetPlatform.macOS,
      );
      addTearDown(session.close);

      final authUri = Uri.parse(
        'https://auth.example.com/authorize'
        '?redirect_uri=http%3A%2F%2Flocalhost%3A$callbackPort%2Fcb',
      );
      final result = await session.openUrl(authUri);
      expect(result.loopbackForwarded, isFalse);
      expect(result.loopbackBindFailed, isTrue);
      expect(session.hasActiveLoopbackForward, isFalse);
      expect(attemptedAddresses, [InternetAddress.loopbackIPv4]);
    });

    test(
      'succeeds on localhost when IPv6 loopback is unavailable on this host',
      () async {
        final unavailableCodes = Platform.isWindows
            ? const [10047, 10049]
            : (Platform.isMacOS || Platform.isIOS
                  ? const [47, 49]
                  : const [97, 99]);

        for (final code in unavailableCodes) {
          final probe = await ServerSocket.bind(
            InternetAddress.loopbackIPv4,
            0,
          );
          final callbackPort = probe.port;
          await probe.close();

          final session = AcpAuthBrowserSession(
            remoteConnector: (_, _) async => _FakeForwardChannel(),
            bindServerSocket: (address, port, {bool v6Only = false}) {
              if (address == InternetAddress.loopbackIPv6) {
                throw SocketException(
                  'IPv6 unavailable',
                  osError: OSError('IPv6 unavailable', code),
                );
              }
              return ServerSocket.bind(address, port, v6Only: v6Only);
            },
            urlLauncher: (_, {required mode}) async => true,
            platform: TargetPlatform.macOS,
          );

          final authUri = Uri.parse(
            'https://auth.example.com/authorize'
            '?redirect_uri=http%3A%2F%2Flocalhost%3A$callbackPort%2Fcb',
          );
          final result = await session.openUrl(authUri);
          expect(result.loopbackForwarded, isTrue);
          expect(result.loopbackBindFailed, isFalse);
          expect(session.hasActiveLoopbackForward, isTrue);
          await session.close();
        }
      },
    );

    test('reuses overlapping localhost and 127.0.0.1 listeners within a URL and across reopens', () async {
      final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final callbackPort = probe.port;
      await probe.close();

      final bindCalls = <(InternetAddress, int)>[];
      final modes = <LaunchMode>[];
      final session = AcpAuthBrowserSession(
        remoteConnector: (_, _) async => _FakeForwardChannel(),
        bindServerSocket: (address, port, {bool v6Only = false}) {
          bindCalls.add((address, port));
          return ServerSocket.bind(address, port, v6Only: v6Only);
        },
        urlLauncher: (_, {required mode}) async {
          modes.add(mode);
          return true;
        },
        platform: TargetPlatform.iOS,
      );
      addTearDown(session.close);

      final authUri = Uri.parse(
        'https://auth.example.com/authorize'
        '?redirect_uri=http%3A%2F%2Flocalhost%3A$callbackPort%2Fcb'
        '&fallback=http%3A%2F%2F127.0.0.1%3A$callbackPort%2Fcb',
      );

      final first = await session.openUrl(authUri);
      expect(first.launched, isTrue);
      expect(first.hasLoopbackTarget, isTrue);
      expect(first.loopbackForwarded, isTrue);
      expect(first.loopbackBindFailed, isFalse);
      expect(first.usedInAppBrowser, isTrue);
      expect(
        bindCalls.where((call) => call.$1 == InternetAddress.loopbackIPv4),
        hasLength(1),
      );
      expect(
        bindCalls.where((call) => call.$1 == InternetAddress.loopbackIPv6),
        hasLength(1),
      );

      final bindCountAfterFirst = bindCalls.length;
      final reopened = await session.openUrl(authUri);
      expect(reopened.launched, isTrue);
      expect(reopened.loopbackForwarded, isTrue);
      expect(reopened.loopbackBindFailed, isFalse);
      expect(reopened.usedInAppBrowser, isTrue);
      expect(bindCalls, hasLength(bindCountAfterFirst));
      expect(modes, [LaunchMode.inAppBrowserView, LaunchMode.inAppBrowserView]);

      final socket = await Socket.connect(
        InternetAddress.loopbackIPv4,
        callbackPort,
      );
      socket.write('GET /cb?code=overlap HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n');
      await socket.flush();
      final response = await utf8.decoder.bind(socket).join();
      expect(response, contains('200 OK'));
      // Hang up, so the tear-down close() has no relay left to drain.
      await socket.close();
    });

    test('reuses 127.0.0.1 listener for localhost and expands remote fallback candidates', () async {
      final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final callbackPort = probe.port;
      await probe.close();

      final bindCalls = <InternetAddress>[];
      final attemptedRemoteHosts = <String>[];
      final session = AcpAuthBrowserSession(
        remoteConnector: (remoteHost, remotePort) async {
          expect(remotePort, callbackPort);
          attemptedRemoteHosts.add(remoteHost);
          if (remoteHost == '127.0.0.1') {
            throw const SocketException('IPv4 remote not listening');
          }
          return _FakeForwardChannel();
        },
        bindServerSocket: (address, port, {bool v6Only = false}) {
          bindCalls.add(address);
          return ServerSocket.bind(address, port, v6Only: v6Only);
        },
        urlLauncher: (_, {required mode}) async => true,
        platform: TargetPlatform.iOS,
      );
      addTearDown(session.close);

      final authUri = Uri.parse(
        'https://auth.example.com/authorize'
        '?redirect_uri=http%3A%2F%2F127.0.0.1%3A$callbackPort%2Fcb'
        '&fallback=http%3A%2F%2Flocalhost%3A$callbackPort%2Fcb',
      );

      final result = await session.openUrl(authUri);
      expect(result.loopbackForwarded, isTrue);
      expect(result.loopbackBindFailed, isFalse);
      expect(result.usedInAppBrowser, isTrue);
      expect(
        bindCalls.where((address) => address == InternetAddress.loopbackIPv4),
        hasLength(1),
      );
      expect(
        bindCalls.where((address) => address == InternetAddress.loopbackIPv6),
        hasLength(1),
      );

      // Even though 127.0.0.1 was bound first, adding localhost must allow
      // the shared IPv4 listener to fall back to remote ::1.
      final socket = await Socket.connect(
        InternetAddress.loopbackIPv4,
        callbackPort,
      );
      socket.write('GET /cb?code=v6fallback HTTP/1.1\r\n\r\n');
      await socket.flush();
      final response = await utf8.decoder.bind(socket).join();
      expect(response, contains('200 OK'));
      expect(attemptedRemoteHosts, ['127.0.0.1', '::1']);
      // Hang up, so the tear-down close() has no relay left to drain.
      await socket.close();
    });

    test('serializes concurrent overlapping localhost and 127.0.0.1 bindings on the same port', () async {
      final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final callbackPort = probe.port;
      await probe.close();

      final bindCalls = <InternetAddress>[];
      final firstBindStarted = Completer<void>();
      final allowFirstBind = Completer<void>();
      final session = AcpAuthBrowserSession(
        remoteConnector: (_, _) async => _FakeForwardChannel(),
        bindServerSocket: (address, port, {bool v6Only = false}) async {
          bindCalls.add(address);
          if (address == InternetAddress.loopbackIPv4 &&
              !firstBindStarted.isCompleted) {
            firstBindStarted.complete();
            await allowFirstBind.future;
          }
          return ServerSocket.bind(address, port, v6Only: v6Only);
        },
        urlLauncher: (_, {required mode}) async => true,
        platform: TargetPlatform.iOS,
      );
      addTearDown(session.close);

      final localhostOpen = session.openUrl(
        Uri.parse(
          'https://auth.example.com/authorize'
          '?redirect_uri=http%3A%2F%2Flocalhost%3A$callbackPort%2Fcb',
        ),
      );
      await firstBindStarted.future;
      final ipv4Open = session.openUrl(
        Uri.parse(
          'https://auth.example.com/authorize'
          '?redirect_uri=http%3A%2F%2F127.0.0.1%3A$callbackPort%2Fcb',
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      allowFirstBind.complete();

      final results = await Future.wait([localhostOpen, ipv4Open]);
      expect(results[0].loopbackForwarded, isTrue);
      expect(results[0].loopbackBindFailed, isFalse);
      expect(results[0].usedInAppBrowser, isTrue);
      expect(results[1].loopbackForwarded, isTrue);
      expect(results[1].loopbackBindFailed, isFalse);
      expect(results[1].usedInAppBrowser, isTrue);
      expect(
        bindCalls.where((address) => address == InternetAddress.loopbackIPv4),
        hasLength(1),
      );
    });

    test('preserves existing 127.0.0.1 listener when overlapping localhost IPv6 bind conflicts and recovers on retry', () async {
      final eaddrinuse = Platform.isWindows
          ? 10048
          : (Platform.isMacOS || Platform.isIOS ? 48 : 98);

      final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final callbackPort = probe.port;
      await probe.close();

      var simulateV6Conflict = true;
      final bindCalls = <InternetAddress>[];
      final session = AcpAuthBrowserSession(
        remoteConnector: (_, _) async => _FakeForwardChannel(),
        bindServerSocket: (address, port, {bool v6Only = false}) {
          bindCalls.add(address);
          if (simulateV6Conflict && address == InternetAddress.loopbackIPv6) {
            throw SocketException(
              'Address already in use',
              osError: OSError('Address already in use', eaddrinuse),
            );
          }
          return ServerSocket.bind(address, port, v6Only: v6Only);
        },
        urlLauncher: (_, {required mode}) async => true,
        platform: TargetPlatform.iOS,
      );
      addTearDown(session.close);

      final authUri = Uri.parse(
        'https://auth.example.com/authorize'
        '?redirect_uri=http%3A%2F%2F127.0.0.1%3A$callbackPort%2Fcb'
        '&fallback=http%3A%2F%2Flocalhost%3A$callbackPort%2Fcb',
      );

      final conflict = await session.openUrl(authUri);
      expect(conflict.loopbackForwarded, isTrue);
      expect(conflict.loopbackBindFailed, isTrue);
      expect(conflict.usedInAppBrowser, isFalse);
      expect(session.hasActiveLoopbackForward, isTrue);

      // Existing 127.0.0.1 listener remains active despite localhost IPv6 conflict.
      final socket = await Socket.connect(
        InternetAddress.loopbackIPv4,
        callbackPort,
      );
      socket.write('GET /cb?code=still-live HTTP/1.1\r\n\r\n');
      await socket.flush();
      expect(await utf8.decoder.bind(socket).join(), contains('200 OK'));
      // Hang up, so the tear-down close() has no relay left to drain.
      await socket.close();

      simulateV6Conflict = false;
      final retry = await session.openUrl(authUri);
      expect(retry.loopbackForwarded, isTrue);
      expect(retry.loopbackBindFailed, isFalse);
      expect(retry.usedInAppBrowser, isTrue);
      expect(
        bindCalls.where((address) => address == InternetAddress.loopbackIPv4),
        hasLength(1),
      );
    });

    test('keeps explicit [::1] callback restricted to remote ::1 without IPv4 fallback', () async {
      ServerSocket probe;
      try {
        probe = await ServerSocket.bind(
          InternetAddress.loopbackIPv6,
          0,
          v6Only: true,
        );
      } on SocketException {
        return;
      }
      final callbackPort = probe.port;
      await probe.close();

      final attemptedRemoteHosts = <String>[];
      final session = AcpAuthBrowserSession(
        remoteConnector: (remoteHost, remotePort) async {
          expect(remotePort, callbackPort);
          attemptedRemoteHosts.add(remoteHost);
          if (remoteHost == '::1') {
            throw const SocketException('IPv6 remote not listening');
          }
          return _FakeForwardChannel();
        },
        urlLauncher: (_, {required mode}) async => true,
        platform: TargetPlatform.iOS,
      );
      addTearDown(session.close);

      final authUri = Uri.parse(
        'https://auth.example.com/authorize'
        '?redirect_uri=http%3A%2F%2F%5B%3A%3A1%5D%3A$callbackPort%2Fcb',
      );

      final result = await session.openUrl(authUri);
      expect(result.loopbackForwarded, isTrue);
      expect(result.loopbackBindFailed, isFalse);
      expect(result.usedInAppBrowser, isTrue);

      final socket = await Socket.connect(
        InternetAddress.loopbackIPv6,
        callbackPort,
      );
      addTearDown(socket.destroy);
      final received = StringBuffer();
      try {
        socket.write(
          'GET /cb?code=secret-code&state=secret-state HTTP/1.1\r\n'
          'Host: [::1]\r\n\r\n',
        );
        await socket.flush();
        await for (final chunk in utf8.decoder.bind(socket)) {
          received.write(chunk);
        }
      } on SocketException {
        // Server-side destroy on failed ::1 connect can reset the peer.
      }
      expect(received.toString(), isEmpty);
      expect(attemptedRemoteHosts, ['::1']);
    });

    test('reuses explicit [::1] listener when overlapping localhost target is added', () async {
      ServerSocket probe;
      try {
        probe = await ServerSocket.bind(
          InternetAddress.loopbackIPv6,
          0,
          v6Only: true,
        );
      } on SocketException {
        return;
      }
      final callbackPort = probe.port;
      await probe.close();

      final bindCalls = <InternetAddress>[];
      final attemptedRemoteHosts = <String>[];
      final session = AcpAuthBrowserSession(
        remoteConnector: (remoteHost, remotePort) async {
          expect(remotePort, callbackPort);
          attemptedRemoteHosts.add(remoteHost);
          if (remoteHost == '::1') {
            throw const SocketException('IPv6 remote not listening');
          }
          return _FakeForwardChannel();
        },
        bindServerSocket: (address, port, {bool v6Only = false}) {
          bindCalls.add(address);
          return ServerSocket.bind(address, port, v6Only: v6Only);
        },
        urlLauncher: (_, {required mode}) async => true,
        platform: TargetPlatform.iOS,
      );
      addTearDown(session.close);

      final authUri = Uri.parse(
        'https://auth.example.com/authorize'
        '?redirect_uri=http%3A%2F%2F%5B%3A%3A1%5D%3A$callbackPort%2Fcb'
        '&fallback=http%3A%2F%2Flocalhost%3A$callbackPort%2Fcb',
      );

      final result = await session.openUrl(authUri);
      expect(result.loopbackForwarded, isTrue);
      expect(result.loopbackBindFailed, isFalse);
      expect(result.usedInAppBrowser, isTrue);
      expect(
        bindCalls.where((address) => address == InternetAddress.loopbackIPv6),
        hasLength(1),
      );
      expect(
        bindCalls.where((address) => address == InternetAddress.loopbackIPv4),
        hasLength(1),
      );

      final socket = await Socket.connect(
        InternetAddress.loopbackIPv6,
        callbackPort,
      );
      socket.write('GET /cb?code=v4fallback HTTP/1.1\r\n\r\n');
      await socket.flush();
      final response = await utf8.decoder.bind(socket).join();
      expect(response, contains('200 OK'));
      expect(attemptedRemoteHosts, ['::1', '127.0.0.1']);
      // Hang up, so the tear-down close() has no relay left to drain.
      await socket.close();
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

    test('skips Grok _x.ai/auth/get_url polling when bridge lacks private response routing', () async {
      final authUrls = StreamController<Uri>.broadcast();
      var getUrlCalls = 0;

      final connector = _AuthTestConnector(
        authBrowserUrls: authUrls,
        supportsPrivateAuthUrlPolling: false,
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
              Future<void>.delayed(const Duration(milliseconds: 350)).then((_) {
                transport.receive({
                  'jsonrpc': '2.0',
                  'id': id,
                  'result': const <String, Object?>{},
                });
              }),
            );
          } else if (method == '_x.ai/auth/get_url') {
            getUrlCalls++;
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
          urlLauncher: (_, {required mode}) async => true,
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

      await manager.startNewSession(
        hostId: 1,
        providerId: AcpBuiltinProviderIds.grokBuild,
        cwd: '/repo',
        chooseAuthentication: (request) async {
          final err = await request.authenticate(request.methods.single);
          expect(err, isNull);
          return const AcpAuthenticationCompleted();
        },
      );

      expect(getUrlCalls, 0);
    });

    test('cancellation closes browser session promptly with pending launcher and skips external fallback', () async {
      final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final callbackPort = probe.port;
      await probe.close();

      final authUrls = StreamController<Uri>.broadcast();
      final launchStarted = Completer<void>();
      final launchCompleter = Completer<bool>();
      final modes = <LaunchMode>[];
      var dismissCount = 0;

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
            authUrls.add(
              Uri.parse(
                'https://accounts.x.ai/oauth2/authorize'
                '?redirect_uri=http%3A%2F%2F127.0.0.1%3A$callbackPort%2Fcb',
              ),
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
          remoteConnector: (_, _) async => _FakeForwardChannel(),
          urlLauncher: (_, {required mode}) {
            modes.add(mode);
            if (!launchStarted.isCompleted) launchStarted.complete();
            return launchCompleter.future;
          },
          closeInAppBrowser: () async => dismissCount++,
          platform: TargetPlatform.iOS,
        ),
      );
      addTearDown(() async {
        if (!launchCompleter.isCompleted) launchCompleter.complete(false);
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
          final cancellation = AcpRequestCancellation();
          final authFuture = request.authenticate(
            request.methods.single,
            cancellation: cancellation,
            onBrowserLaunch: reported.add,
          );
          await launchStarted.future.timeout(const Duration(seconds: 2));
          expect(modes, [LaunchMode.inAppBrowserView]);

          cancellation.cancel();
          final error = await authFuture.timeout(const Duration(seconds: 2));
          expect(error, isNotNull);
          return null;
        },
      );

      // Session was already closed before the launcher resolved, so the
      // loopback port is released immediately.
      final rebound = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        callbackPort,
      );
      await rebound.close();

      // Completing the stale in-app launcher with `false` must not fall back
      // to an external browser or deliver a late launch callback.
      launchCompleter.complete(false);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(modes, [LaunchMode.inAppBrowserView]);
      expect(dismissCount, 0);
      expect(reported, isEmpty);
    });
  });
}
