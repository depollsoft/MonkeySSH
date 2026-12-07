/// Opens agent sign-in URLs on the user's device, transparently forwarding
/// any loopback OAuth callback ports over the host's active SSH session.
///
/// Sign-in URLs can carry OAuth state, PKCE challenges, login hints, or
/// one-time device codes and are never logged or persisted.
library;

import 'dart:async';
import 'dart:io';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';
import 'package:url_launcher/url_launcher.dart';

import '../models/acp_authentication.dart';
import 'diagnostics_log_service.dart';
import 'port_forward_browser_service.dart';
import 'ssh_service.dart';

/// Maximum URL length accepted for device sign-in browser launches.
const acpAuthMaxUrlLength = 8192;

const _maxLoopbackTargetsPerUrl = 4;
const _maxQueryDecodeDepth = 2;

/// Returns true only when [error] is an OS socket error indicating that the
/// requested loopback address family is unavailable on this host (as opposed
/// to a port conflict like `EADDRINUSE` or permission failure like `EACCES`).
bool _isAddressFamilyUnavailableError(Object error) {
  if (error is! SocketException) return false;
  final code = error.osError?.errorCode;
  if (code == null || code == OSError.noErrorCode) return false;
  if (Platform.isMacOS || Platform.isIOS) {
    // Darwin: EPROTONOSUPPORT (43), EPFNOSUPPORT (46), EAFNOSUPPORT (47),
    // EADDRNOTAVAIL (49).
    return code == 43 || code == 46 || code == 47 || code == 49;
  }
  if (Platform.isLinux || Platform.isAndroid) {
    // Linux/Android: EPROTONOSUPPORT (93), EPFNOSUPPORT (96),
    // EAFNOSUPPORT (97), EADDRNOTAVAIL (99).
    return code == 93 || code == 96 || code == 97 || code == 99;
  }
  if (Platform.isWindows) {
    // Winsock: WSAEPROTONOSUPPORT (10043), WSAEPFNOSUPPORT (10046),
    // WSAEAFNOSUPPORT (10047), WSAEADDRNOTAVAIL (10049).
    return code == 10043 || code == 10046 || code == 10047 || code == 10049;
  }
  return false;
}

/// Parses [raw] as a safe `http(s)` sign-in address with a non-empty host,
/// no embedded userinfo, no control/whitespace characters, and bounded length.
Uri? parseSafeAcpAuthUri(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty || trimmed.length > acpAuthMaxUrlLength) {
    return null;
  }
  for (var i = 0; i < trimmed.length; i++) {
    final code = trimmed.codeUnitAt(i);
    if (code <= 0x20 || code == 0x7f) {
      return null;
    }
  }
  final uri = Uri.tryParse(trimmed);
  if (uri == null) return null;
  final scheme = uri.scheme.toLowerCase();
  if (scheme != 'http' && scheme != 'https') return null;
  if (!uri.hasAuthority || uri.host.isEmpty || uri.userInfo.isNotEmpty) {
    return null;
  }
  return uri;
}

/// A remote loopback HTTP endpoint referenced by a sign-in URL (either
/// directly or as a query parameter such as `redirect_uri`).
@immutable
final class AcpAuthLoopbackTarget {
  /// Creates a loopback callback target.
  const AcpAuthLoopbackTarget({
    required this.host,
    required this.port,
    required this.isLocalhostName,
    required this.isIpv6,
  });

  /// Normalized host literal (`127.0.0.1`, `::1`, `localhost`, etc.).
  final String host;

  /// Explicit TCP port (`1..65535`).
  final int port;

  /// Whether the target uses a `localhost` hostname (requiring both IPv4 and
  /// IPv6 loopback listeners when available).
  final bool isLocalhostName;

  /// Whether the target is an IPv6 loopback literal (`::1`).
  final bool isIpv6;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AcpAuthLoopbackTarget &&
          host == other.host &&
          port == other.port &&
          isLocalhostName == other.isLocalhostName &&
          isIpv6 == other.isIpv6;

  @override
  int get hashCode => Object.hash(host, port, isLocalhostName, isIpv6);
}

/// Extracts remote loopback callback endpoints from [uri] and its query
/// parameters (for example OAuth `redirect_uri=http://127.0.0.1:1455/callback`
/// or `redirect_uri=http://localhost:58367/callback`).
List<AcpAuthLoopbackTarget> extractAcpAuthLoopbackTargets(Uri uri) {
  final targets = <AcpAuthLoopbackTarget>[];
  final seen = <String>{};

  void addIfLoopback(Uri candidate) {
    if (targets.length >= _maxLoopbackTargetsPerUrl) return;
    final scheme = candidate.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') return;
    if (!candidate.hasPort || candidate.port <= 0 || candidate.port > 65535) {
      return;
    }
    final normalizedHost = normalizeHostLiteral(candidate.host);
    if (!isPortForwardLoopbackHost(normalizedHost)) return;
    final isLocalhostName =
        normalizedHost == 'localhost' || normalizedHost.endsWith('.localhost');
    final isIpv6 = normalizedHost == '::1';
    final canonicalHost = isLocalhostName ? 'localhost' : normalizedHost;
    final key = '$canonicalHost:${candidate.port}';
    if (!seen.add(key)) return;
    targets.add(
      AcpAuthLoopbackTarget(
        host: canonicalHost,
        port: candidate.port,
        isLocalhostName: isLocalhostName,
        isIpv6: isIpv6,
      ),
    );
  }

  void walk(Uri current, int depth) {
    if (targets.length >= _maxLoopbackTargetsPerUrl) return;
    addIfLoopback(current);
    if (depth >= _maxQueryDecodeDepth || current.query.isEmpty) return;
    for (final values in current.queryParametersAll.values) {
      for (final value in values) {
        if (targets.length >= _maxLoopbackTargetsPerUrl) return;
        final trimmed = value.trim();
        if (!trimmed.startsWith('http://') &&
            !trimmed.startsWith('https://') &&
            !trimmed.startsWith('HTTP://') &&
            !trimmed.startsWith('HTTPS://')) {
          continue;
        }
        final nested = parseSafeAcpAuthUri(trimmed);
        if (nested != null) {
          walk(nested, depth + 1);
        }
      }
    }
  }

  walk(uri, 0);
  return List<AcpAuthLoopbackTarget>.unmodifiable(targets);
}

/// Bidirectional remote channel used to relay an ephemeral loopback callback.
abstract interface class AcpAuthForwardChannel {
  /// Bytes received from the remote loopback listener.
  Stream<List<int>> get stream;

  /// Sends [data] to the remote loopback listener.
  void add(List<int> data);

  /// Half-closes only the upload direction so the remote loopback listener
  /// still has a chance to send its HTTP callback response over [stream].
  Future<void> closeWrite();

  /// Force-destroys the remote channel immediately in both directions without
  /// waiting for the remote peer to close.
  void destroy();
}

/// Opens a forwarded TCP connection to [remoteHost]:[remotePort] on the remote
/// host.
typedef AcpAuthRemoteConnector = Future<AcpAuthForwardChannel> Function(
  String remoteHost,
  int remotePort,
);

/// Launches [uri] in a browser using [mode].
typedef AcpAuthUrlLauncher = Future<bool> Function(
  Uri uri, {
  required LaunchMode mode,
});

/// Dismisses an in-app browser sheet opened for sign-in, if any.
typedef AcpAuthInAppBrowserCloser = Future<void> Function();

/// Binds a local loopback [ServerSocket] on [address]:[port].
typedef AcpAuthServerSocketBinder = Future<ServerSocket> Function(
  InternetAddress address,
  int port, {
  bool v6Only,
});

/// Outcome of opening a sign-in URL on the user's device.
@immutable
final class AcpAuthBrowserOpenResult {
  /// Creates an open result.
  const AcpAuthBrowserOpenResult({
    required this.launched,
    required this.hasLoopbackTarget,
    required this.loopbackForwarded,
    required this.loopbackBindFailed,
    required this.usedInAppBrowser,
  });

  /// Whether the platform reported that the URL launched.
  final bool launched;

  /// Whether the URL referenced a remote loopback callback port.
  final bool hasLoopbackTarget;

  /// Whether MonkeySSH bound a live local SSH tunnel for a callback port.
  final bool loopbackForwarded;

  /// Whether binding a local loopback port failed (for example when already in
  /// use locally, including same-machine SSH).
  final bool loopbackBindFailed;

  /// Whether the URL opened in an in-app browser view (SFSafariViewController
  /// / Chrome Custom Tabs) to keep the local tunnel alive in the foreground.
  final bool usedInAppBrowser;
}

final class _SshAuthForwardChannel implements AcpAuthForwardChannel {
  _SshAuthForwardChannel(this._channel);

  final SSHForwardChannel _channel;

  @override
  Stream<List<int>> get stream => _channel.stream;

  @override
  void add(List<int> data) {
    _channel.sink.add(data is Uint8List ? data : Uint8List.fromList(data));
  }

  @override
  Future<void> closeWrite() => _channel.sink.close();

  @override
  void destroy() => _channel.destroy();
}

/// Manages device browser launches and ephemeral loopback OAuth callback
/// tunnels for a single sign-in flow.
final class AcpAuthBrowserSession {
  /// Creates a browser sign-in session backed by [sshSession] when available.
  AcpAuthBrowserSession({
    SshSession? sshSession,
    AcpAuthRemoteConnector? remoteConnector,
    AcpAuthUrlLauncher? urlLauncher,
    AcpAuthInAppBrowserCloser? closeInAppBrowser,
    AcpAuthServerSocketBinder? bindServerSocket,
    TargetPlatform? platform,
    Duration timeout = acpAgentAuthenticationTimeout,
  }) : _remoteConnector =
           remoteConnector ??
           (sshSession == null
               ? null
               : (remoteHost, remotePort) async => _SshAuthForwardChannel(
                   await sshSession.client.forwardLocal(remoteHost, remotePort),
                 )),
       _urlLauncher = urlLauncher ?? launchUrl,
       _closeInAppBrowser = closeInAppBrowser ?? _defaultCloseInAppBrowser,
       _bindServerSocket = bindServerSocket ?? ServerSocket.bind,
       _platform = platform ?? defaultTargetPlatform,
       _timeout = timeout;

  final AcpAuthRemoteConnector? _remoteConnector;
  final AcpAuthUrlLauncher _urlLauncher;
  final AcpAuthInAppBrowserCloser _closeInAppBrowser;
  final AcpAuthServerSocketBinder _bindServerSocket;
  final TargetPlatform _platform;
  final Duration _timeout;

  final Map<String, List<ServerSocket>> _listeners =
      <String, List<ServerSocket>>{};
  final Map<String, Future<bool>> _inFlightBindings = <String, Future<bool>>{};
  final Set<Future<void>> _activeRelays = <Future<void>>{};
  final Set<Socket> _activeSockets = <Socket>{};
  final Set<AcpAuthForwardChannel> _activeRemotes = <AcpAuthForwardChannel>{};
  final Completer<void> _forceStop = Completer<void>();
  Timer? _safetyTimer;
  var _openedInAppBrowser = false;
  var _closed = false;

  /// Whether this session has been closed.
  bool get isClosed => _closed;

  /// Whether at least one ephemeral loopback callback tunnel is currently live.
  bool get hasActiveLoopbackForward => _listeners.isNotEmpty;

  /// Opens [uri] on this device, first establishing ephemeral same-port SSH
  /// tunnels for any loopback callback targets inside [uri].
  Future<AcpAuthBrowserOpenResult> openUrl(Uri uri) async {
    final safeUri = parseSafeAcpAuthUri(uri.toString());
    if (_closed || safeUri == null) {
      return const AcpAuthBrowserOpenResult(
        launched: false,
        hasLoopbackTarget: false,
        loopbackForwarded: false,
        loopbackBindFailed: false,
        usedInAppBrowser: false,
      );
    }

    final targets = extractAcpAuthLoopbackTargets(safeUri);
    var loopbackForwarded = false;
    var loopbackBindFailed = false;
    if (targets.isNotEmpty && _remoteConnector != null) {
      for (final target in targets) {
        final bound = await _ensureLoopbackForward(target);
        if (bound) {
          loopbackForwarded = true;
        } else {
          loopbackBindFailed = true;
        }
      }
    }
    if (_closed) {
      return AcpAuthBrowserOpenResult(
        launched: false,
        hasLoopbackTarget: targets.isNotEmpty,
        loopbackForwarded: false,
        loopbackBindFailed: loopbackBindFailed,
        usedInAppBrowser: false,
      );
    }

    final isMobile =
        _platform == TargetPlatform.iOS || _platform == TargetPlatform.android;
    final preferInApp = loopbackForwarded && !loopbackBindFailed && isMobile;
    var launched = false;
    var usedInApp = false;
    if (preferInApp) {
      try {
        launched = await _urlLauncher(
          safeUri,
          mode: LaunchMode.inAppBrowserView,
        );
        usedInApp = launched;
      } on Object {
        launched = false;
      }
      if (_closed) {
        if (usedInApp) {
          await _dismissInAppBrowser();
        }
        return AcpAuthBrowserOpenResult(
          launched: false,
          hasLoopbackTarget: targets.isNotEmpty,
          loopbackForwarded: false,
          loopbackBindFailed: loopbackBindFailed,
          usedInAppBrowser: false,
        );
      }
    }
    if (!launched && !_closed) {
      try {
        launched = await _urlLauncher(
          safeUri,
          mode: LaunchMode.externalApplication,
        );
      } on Object {
        launched = false;
      }
    }
    if (usedInApp) {
      if (_closed) {
        await _dismissInAppBrowser();
      } else {
        _openedInAppBrowser = true;
      }
    }
    DiagnosticsLogService.instance.info(
      'acp.auth',
      'browser_open_url',
      fields: {
        'hasLoopbackTarget': targets.isNotEmpty,
        'loopbackForwarded': loopbackForwarded,
        'loopbackBindFailed': loopbackBindFailed,
        'launched': launched,
        'inAppBrowser': usedInApp,
      },
    );
    return AcpAuthBrowserOpenResult(
      launched: launched,
      hasLoopbackTarget: targets.isNotEmpty,
      loopbackForwarded: loopbackForwarded,
      loopbackBindFailed: loopbackBindFailed,
      usedInAppBrowser: usedInApp,
    );
  }

  Future<bool> _ensureLoopbackForward(AcpAuthLoopbackTarget target) {
    final key = '${target.host}:${target.port}';
    if (_listeners.containsKey(key)) return Future<bool>.value(true);
    final existing = _inFlightBindings[key];
    if (existing != null) return existing;
    late final Future<bool> binding;
    binding = _bindLoopbackForward(key, target).whenComplete(() {
      if (identical(_inFlightBindings[key], binding)) {
        _inFlightBindings.remove(key);
      }
    });
    _inFlightBindings[key] = binding;
    return binding;
  }

  Future<void> _closeSockets(List<ServerSocket> sockets) async {
    for (final socket in sockets) {
      try {
        await socket.close();
      } on Object {
        // Already closed.
      }
    }
  }

  Future<bool> _bindLoopbackForward(
    String key,
    AcpAuthLoopbackTarget target,
  ) async {
    if (_closed) return false;
    final bindAddresses = <(InternetAddress, bool)>[
      if (target.isLocalhostName) ...[
        (InternetAddress.loopbackIPv4, false),
        (InternetAddress.loopbackIPv6, true),
      ] else if (target.isIpv6)
        (InternetAddress.loopbackIPv6, true)
      else
        (
          InternetAddress.tryParse(target.host) ?? InternetAddress.loopbackIPv4,
          false,
        ),
    ];

    final boundSockets = <ServerSocket>[];
    for (final (address, v6Only) in bindAddresses) {
      if (_closed) {
        await _closeSockets(boundSockets);
        return false;
      }
      try {
        final server = await _bindServerSocket(
          address,
          target.port,
          v6Only: v6Only,
        );
        if (_closed) {
          await _closeSockets([server, ...boundSockets]);
          return false;
        }
        boundSockets.add(server);
      } on Object catch (error) {
        if (target.isLocalhostName && _isAddressFamilyUnavailableError(error)) {
          // For `localhost`, tolerate an unavailable address family (such as
          // hosts with IPv6 loopback disabled) as long as the other family
          // binds cleanly.
          continue;
        }
        // Any other failure (such as EADDRINUSE on either IPv4 or IPv6) means
        // an unrelated local service may receive the callback; tear down any
        // partial listener so the port-conflict warning appears and retries
        // can bind cleanly once the port is freed.
        await _closeSockets(boundSockets);
        DiagnosticsLogService.instance.warning(
          'acp.auth',
          'loopback_forward_bind_failed',
          fields: {
            'addressFamily': address.type.name,
            'partialConflict': boundSockets.isNotEmpty,
            'errorType': error.runtimeType.toString(),
          },
        );
        return false;
      }
    }
    if (_closed) {
      await _closeSockets(boundSockets);
      return false;
    }
    if (boundSockets.isEmpty) {
      DiagnosticsLogService.instance.warning(
        'acp.auth',
        'loopback_forward_bind_failed',
      );
      return false;
    }
    (_listeners[key] ??= <ServerSocket>[]).addAll(boundSockets);
    _safetyTimer ??= Timer(_timeout, () => unawaited(close()));
    for (final server in boundSockets) {
      server.listen(
        (socket) => _handleAcceptedSocket(socket, target),
        onError: (Object _) {},
      );
    }
    return true;
  }

  void _handleAcceptedSocket(Socket localSocket, AcpAuthLoopbackTarget target) {
    if (_closed) {
      localSocket.destroy();
      return;
    }
    final connector = _remoteConnector;
    if (connector == null) {
      localSocket.destroy();
      return;
    }
    _activeSockets.add(localSocket);
    late final Future<void> relay;
    relay = _relayConnection(localSocket, target, connector).whenComplete(() {
      _activeSockets.remove(localSocket);
      _activeRelays.remove(relay);
    });
    _activeRelays.add(relay);
  }

  Future<void> _relayConnection(
    Socket localSocket,
    AcpAuthLoopbackTarget target,
    AcpAuthRemoteConnector connector,
  ) async {
    AcpAuthForwardChannel? remote;
    final candidates = <String>[
      if (target.isLocalhostName) ...[
        '127.0.0.1',
        '::1',
      ] else if (target.isIpv6) ...[
        '::1',
        '127.0.0.1',
      ] else
        target.host,
    ];
    for (final remoteHost in candidates) {
      if (_forceStop.isCompleted) break;
      final connecting = connector(remoteHost, target.port)
          .then<AcpAuthForwardChannel?>((channel) {
            if (_forceStop.isCompleted) {
              try {
                channel.destroy();
              } on Object {
                // Already destroyed.
              }
              return null;
            }
            return channel;
          }, onError: (Object _) => null);
      remote = await Future.any<AcpAuthForwardChannel?>([
        connecting,
        _forceStop.future.then((_) => null),
      ]);
      if (remote != null || _forceStop.isCompleted) break;
    }
    if (remote == null) {
      localSocket.destroy();
      return;
    }

    final activeRemote = remote;
    _activeRemotes.add(activeRemote);
    final done = Completer<void>();
    StreamSubscription<Uint8List>? localSub;
    StreamSubscription<List<int>>? remoteSub;
    Future<void>? uploadClose;
    Future<void>? downloadClose;
    var localDone = false;
    var remoteDone = false;
    var aborted = false;

    void abort() {
      aborted = true;
      if (!done.isCompleted) done.complete();
    }

    void checkBothDone() {
      if (localDone && remoteDone && !done.isCompleted) {
        done.complete();
      }
    }

    unawaited(_forceStop.future.then((_) => abort()));

    try {
      localSub = localSocket.listen(
        (data) {
          try {
            activeRemote.add(data);
          } on Object {
            abort();
          }
        },
        onDone: () {
          localDone = true;
          // Local TCP EOF may be a write-side half-close while the browser
          // still waits for the HTTP callback response: close only the upload
          // direction and keep reading from the remote channel.
          uploadClose = Future<void>.sync(activeRemote.closeWrite)
              .catchError((Object _) {
                abort();
              });
          checkBothDone();
        },
        onError: (Object _) => abort(),
        cancelOnError: true,
      );
      remoteSub = activeRemote.stream.listen(
        (data) {
          try {
            localSocket.add(data);
          } on Object {
            abort();
          }
        },
        onDone: () {
          remoteDone = true;
          // Flush and half-close the local write side so the browser receives
          // the full HTTP callback response and sees EOF on its read side.
          downloadClose = Future<void>.sync(localSocket.close)
              .catchError((Object _) {
                abort();
              });
          checkBothDone();
        },
        onError: (Object _) => abort(),
        cancelOnError: true,
      );

      await done.future;

      if (aborted || _forceStop.isCompleted) {
        localSocket.destroy();
        try {
          activeRemote.destroy();
        } on Object {
          // Channel already destroyed.
        }
        unawaited(localSub.cancel().catchError((Object _) {}));
        unawaited(remoteSub.cancel().catchError((Object _) {}));
      } else {
        await localSub.cancel();
        await remoteSub.cancel();
        final pendingCloses = <Future<void>>[?uploadClose, ?downloadClose];
        if (pendingCloses.isNotEmpty) {
          await Future.any<void>([
            Future.wait(pendingCloses).catchError((Object _) => const <void>[]),
            _forceStop.future,
          ]);
        }
        if (downloadClose == null && !_forceStop.isCompleted) {
          try {
            await Future.any<void>([localSocket.close(), _forceStop.future]);
          } on Object {
            localSocket.destroy();
          }
        }
        if (_forceStop.isCompleted) {
          localSocket.destroy();
        }
      }
    } finally {
      _activeRemotes.remove(activeRemote);
      try {
        activeRemote.destroy();
      } on Object {
        // Channel already destroyed.
      }
    }
  }

  Future<void> _dismissInAppBrowser() async {
    try {
      await _closeInAppBrowser();
    } on Object {
      // Platform may not support programmatic dismissal or it already closed.
    }
  }

  /// Stops accepting new callback connections, dismisses an in-app browser
  /// view if one was opened, and gives in-flight callback responses up to
  /// [drain] to finish flushing before closing sockets.
  Future<void> close({
    Duration drain = const Duration(milliseconds: 1500),
  }) async {
    if (_closed) return;
    _closed = true;
    _safetyTimer?.cancel();
    _safetyTimer = null;

    final servers = _listeners.values.expand((list) => list).toList();
    _listeners.clear();
    for (final server in servers) {
      try {
        await server.close();
      } on Object {
        // Already closed.
      }
    }

    if (_openedInAppBrowser) {
      _openedInAppBrowser = false;
      await _dismissInAppBrowser();
    }

    if (_activeRelays.isNotEmpty) {
      try {
        await Future.wait(_activeRelays.toList()).timeout(drain);
      } on Object {
        // Drain timed out; force-destroy remaining endpoints below.
      }
    }
    if (!_forceStop.isCompleted) {
      _forceStop.complete();
    }
    for (final socket in _activeSockets.toList()) {
      socket.destroy();
    }
    _activeSockets.clear();
    for (final remote in _activeRemotes.toList()) {
      try {
        remote.destroy();
      } on Object {
        // Channel already destroyed.
      }
    }
    _activeRemotes.clear();
  }
}

Future<void> _defaultCloseInAppBrowser() async {
  try {
    await closeInAppWebView();
  } on Object {
    // Unsupported on desktop platforms or already dismissed.
  }
}
