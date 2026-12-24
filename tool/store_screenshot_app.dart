// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/app/app.dart';
import 'package:monkeyssh/app/app_metadata.dart';
import 'package:monkeyssh/app/router.dart';
import 'package:monkeyssh/app/routes.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/data/repositories/host_repository.dart';
import 'package:monkeyssh/data/repositories/key_repository.dart';
import 'package:monkeyssh/data/security/secret_encryption_service.dart';
import 'package:monkeyssh/domain/models/monetization.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/services/host_key_prompt_handler_provider.dart';
import 'package:monkeyssh/domain/services/host_key_verification.dart';
import 'package:monkeyssh/domain/services/local_notification_service.dart';
import 'package:monkeyssh/domain/services/monetization_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_installer_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_service.dart';
import 'package:monkeyssh/domain/services/port_forward_browser_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/domain/services/terminal_notification.dart';
import 'package:monkeyssh/presentation/screens/port_forward_browser_screen.dart';
import 'package:monkeyssh/presentation/widgets/display_fold.dart';
import 'package:monkeyssh/presentation/widgets/monkey_terminal_view.dart';
import 'package:xterm/xterm.dart' show Terminal, TerminalKey;

const _targetName = String.fromEnvironment('STORE_SCREENSHOT_TARGET');

/// Comma-separated scenes to capture.
const _selectedScenes = String.fromEnvironment('STORE_SCREENSHOT_SCENES');
const _sshPort = int.fromEnvironment('STORE_SCREENSHOT_SSH_PORT');
const _sshUsername = String.fromEnvironment('STORE_SCREENSHOT_SSH_USERNAME');
const _sshPrivateKeyB64 = String.fromEnvironment(
  'STORE_SCREENSHOT_SSH_PRIVATE_KEY_B64',
);
const _sshHostKeyB64 = String.fromEnvironment(
  'STORE_SCREENSHOT_SSH_HOST_KEY_B64',
);
const _sshHostKeyFingerprint = String.fromEnvironment(
  'STORE_SCREENSHOT_SSH_HOST_KEY_FINGERPRINT',
);
const _muxSessionName = String.fromEnvironment('STORE_SCREENSHOT_MUX_SESSION');
const _workspacePath = String.fromEnvironment(
  'STORE_SCREENSHOT_WORKSPACE_PATH',
  defaultValue: '/Users/Shared/monkeyssh-release-workspace',
);
// Window names scripts/store_demo_workspace.py gives the live workspace. The app
// shows the title each agent gives its chat, so scenes look those up by name.
const _fixWindow = 'Fix the bunch discount';
const _deployWindow = 'Ship the discount fix';
const _reviewWindow = 'Ask Codex for a review';
const _vimWindow = 'vim';
// The key of the bar that phones fold the window list into.
const _windowBar = 'tmux-handle-bar';
// The key of the folded tool calls of an answer.
const _toolCalls = 'acp-tool-group-header';
// How the key starts of the row that opens the work of another agent.
const _handedOff = 'subagent-child';
const _requiredWindows = {_fixWindow, _deployWindow, _reviewWindow, _vimWindow};
const _keyName = _onMac ? 'Laptop key' : 'Phone key';
const _keyFingerprint = _onMac ? 'laptop-key' : 'phone-key';
const _previewForwardName = 'Banana Stand';
// The dev server's port on the capture host.
const _previewPort = int.fromEnvironment('STORE_SCREENSHOT_PREVIEW_PORT');
const _themeMode = String.fromEnvironment(
  'STORE_SCREENSHOT_THEME_MODE',
  defaultValue: 'dark',
);
const _postReadyCaptureDelay = Duration(
  milliseconds: int.fromEnvironment(
    'STORE_SCREENSHOT_SCENE_HOLD_MS',
    defaultValue: 3000,
  ),
);
const _videoDemoMode = bool.fromEnvironment('STORE_SCREENSHOT_VIDEO_DEMO');
const _fallbackOffer = MonetizationOffer(
  id: 'fallback',
  productId: 'store-screenshot-fallback',
  billingPeriod: MonetizationBillingPeriod.monthly,
  planLabel: 'Monthly',
  priceLabel: r'$0.00',
  displayPriceLabel: r'$0.00 / month',
  rawPrice: 0,
  currencyCode: 'USD',
  currencySymbol: r'$',
);

class _MockMonetizationService extends Mock implements MonetizationService {}

class _NoOpLocalNotificationService extends LocalNotificationService {
  @override
  Future<bool> initialize() async => false;

  @override
  Future<void> showTmuxAlert({
    required int notificationId,
    required String title,
    required String body,
    required TmuxAlertNotificationPayload payload,
    String? subtitle,
    TerminalNotificationUrgency? urgency,
    TerminalNotificationSound? sound,
    Duration? timeout,
  }) async {}
}

// Product page order. Must match store/scenes.json.
const _sceneNames = <String>[
  'chat',
  'approval',
  'handoff',
  'windows',
  'home',
  'preview',
  'terminal',
  'trust',
];

/// How the iPhone Duo is held for a capture, and the window it gives the app.
enum _DuoPose {
  /// Folded shut: the outer display, upright, with the vertical bar.
  closed(Size(466, 678), null),

  /// Opened flat and held wide: the inner display; the crease is ignored.
  open(Size(951, 669), null),

  /// Half open and held like a book: pages side by side.
  book(Size(951, 669), Axis.vertical),

  /// Half open, turned upright and propped up like a laptop: pages stacked.
  propped(Size(669, 951), Axis.horizontal);

  const _DuoPose(this.window, this.foldAxis);

  final Size window;
  final Axis? foldAxis;
}

// Must match store/scenes.json.
const _duoPoseByScene = <String, _DuoPose>{
  'chat': _DuoPose.open,
  'approval': _DuoPose.closed,
  'handoff': _DuoPose.open,
  'windows': _DuoPose.book,
  'home': _DuoPose.book,
  'preview': _DuoPose.closed,
  'terminal': _DuoPose.propped,
  'trust': _DuoPose.closed,
};

const _targets = <String, TargetPlatform>{
  'ios_phone': TargetPlatform.iOS,
  'ios_ipad': TargetPlatform.iOS,
  'ios_duo': TargetPlatform.iOS,
  'android_phone': TargetPlatform.android,
  'android_7_tablet': TargetPlatform.android,
  'android_10_tablet': TargetPlatform.android,
  'mac': TargetPlatform.macOS,
};

const _onMac = _targetName == 'mac';

/// What StoreCapturePlugin in macos/Runner does for the captures on a Mac.
const _macWindow = MethodChannel('xyz.depollsoft.monkeyssh/store_capture');
const _macWindowSize = Size(1120, 680);

/// The pixels of a Mac capture per point, on every display.
const _macScale = 3.0;

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  final targetPlatform = _targets[_targetName];
  if (targetPlatform == null) {
    stderr.writeln(
      'Unknown STORE_SCREENSHOT_TARGET "$_targetName". '
      'Expected one of: ${_targets.keys.join(', ')}',
    );
    exit(64);
  }
  if (_sshPort <= 0 ||
      _sshUsername.isEmpty ||
      _sshPrivateKeyB64.isEmpty ||
      _sshHostKeyB64.isEmpty ||
      _sshHostKeyFingerprint.isEmpty) {
    stderr.writeln(
      'STORE_SCREENSHOT_SSH_PORT, STORE_SCREENSHOT_SSH_USERNAME, '
      'STORE_SCREENSHOT_SSH_PRIVATE_KEY_B64, STORE_SCREENSHOT_SSH_HOST_KEY_B64, '
      'and STORE_SCREENSHOT_SSH_HOST_KEY_FINGERPRINT are required.',
    );
    exit(64);
  }
  const muxSessionName = _muxSessionName;
  if (muxSessionName.isEmpty) {
    stderr.writeln('STORE_SCREENSHOT_MUX_SESSION is required.');
    exit(64);
  }
  if (_workspacePath.isEmpty) {
    stderr.writeln('STORE_SCREENSHOT_WORKSPACE_PATH is required.');
    exit(64);
  }
  // The keychain of a Mac belongs to its owner.
  // ignore: invalid_use_of_visible_for_testing_member
  FlutterSecureStorage.setMockInitialValues({});
  if (_onMac) {
    // The app would stop drawing behind other windows.
    SystemChannels.lifecycle.setMessageHandler((_) async => null);
  }
  registerFallbackValue(MonetizationFeature.agentLaunchPresets);
  registerFallbackValue(_fallbackOffer);

  debugDefaultTargetPlatformOverride = targetPlatform;

  final database = AppDatabase.forTesting(NativeDatabase.memory());
  final secrets = SecretEncryptionService.forTesting();
  final terminalHostId = await _seedDatabase(
    database,
    secrets,
    targetPlatform,
    muxSessionName,
  );
  final monetizationService = _createMonetizationService();

  runApp(
    ProviderScope(
      overrides: [
        databaseProvider.overrideWithValue(database),
        secretEncryptionServiceProvider.overrideWithValue(secrets),
        appDisplayNameProvider.overrideWithValue(defaultAppName),
        hostKeyPromptHandlerProvider.overrideWith(
          (_) =>
              (_) async => HostKeyTrustDecision.trust,
        ),
        monetizationServiceProvider.overrideWithValue(monetizationService),
        monetizationStateProvider.overrideWith(
          (ref) => monetizationService.states,
        ),
        localNotificationServiceProvider.overrideWithValue(
          _NoOpLocalNotificationService(),
        ),
        sharedClipboardProvider.overrideWith((ref) async => false),
      ],
      child: _StoreScreenshotFlow(terminalHostId: terminalHostId),
    ),
  );
}

MonetizationService _createMonetizationService() {
  const state = MonetizationState(
    billingAvailability: MonetizationBillingAvailability.unavailable,
    entitlements: MonetizationEntitlements.pro(),
    offers: [],
    debugUnlockAvailable: false,
    debugUnlocked: false,
  );
  final service = _MockMonetizationService();
  when(() => service.currentState).thenReturn(state);
  when(() => service.states).thenAnswer((_) => Stream.value(state));
  // ignore: unnecessary_lambdas
  when(() => service.initialize()).thenAnswer((_) => Future<void>.value());
  when(service.refreshStoreEntitlement).thenAnswer((_) async {});
  when(() => service.canUseFeature(any())).thenAnswer((_) async => true);
  when(() => service.purchaseOffer(any())).thenAnswer(
    (_) async => const MonetizationActionResult.cancelled(
      'Purchases are disabled for screenshots.',
    ),
  );
  // ignore: unnecessary_lambdas
  when(() => service.restorePurchases()).thenAnswer(
    (_) => Future.value(
      const MonetizationActionResult.cancelled(
        'Restore is disabled for screenshots.',
      ),
    ),
  );
  // ignore: unnecessary_lambdas
  when(() => service.dispose()).thenAnswer((_) => Future<void>.value());
  return service;
}

Future<int> _seedDatabase(
  AppDatabase database,
  SecretEncryptionService secrets,
  TargetPlatform platform,
  String muxSessionName,
) async {
  final keyRepository = KeyRepository(database, secrets);
  final hostRepository = HostRepository(database, secrets);
  final privateKey = utf8.decode(base64Decode(_sshPrivateKeyB64));
  final publicKey = _placeholderPublicKeyFromPrivateKey(privateKey);
  final hostname = platform == TargetPlatform.android
      ? '10.0.2.2'
      : '127.0.0.1';

  await database
      .into(database.knownHosts)
      .insert(
        KnownHostsCompanion.insert(
          hostname: hostname,
          port: _sshPort,
          keyType: 'ssh-ed25519',
          fingerprint: _sshHostKeyFingerprint,
          hostKey: _sshHostKeyB64,
        ),
      );

  final keyId = await keyRepository.insert(
    SshKeysCompanion.insert(
      name: _keyName,
      keyType: 'ed25519',
      publicKey: publicKey,
      privateKey: privateKey,
      fingerprint: const Value('SHA256:$_keyFingerprint'),
    ),
  );

  // Only the first key logs in anywhere.
  for (final (name, type, fingerprint) in const [
    ('Staging deploys', 'ed25519', 'SHA256:staging-deploys'),
    ('Raspberry Pi', 'ed25519', 'SHA256:raspberry-pi'),
    ('That one old server', 'rsa', 'SHA256:old-server'),
  ]) {
    await keyRepository.insert(
      SshKeysCompanion.insert(
        name: name,
        keyType: type,
        publicKey: publicKey,
        privateKey: privateKey,
        fingerprint: Value(fingerprint),
      ),
    );
  }

  final terminalHostId = await hostRepository.insert(
    HostsCompanion.insert(
      label: 'Mac Studio',
      hostname: hostname,
      port: const Value(_sshPort),
      username: _sshUsername,
      keyId: Value(keyId),
      isFavorite: const Value(true),
      tmuxSessionName: Value(muxSessionName),
      tmuxWorkingDirectory: const Value(_workspacePath),
      remoteMuxBackend: Value(RemoteMuxBackend.monkeyMux.storageValue),
      // The capture scripts open chats through the workspace's MCP tools
      // between devices, and connecting applies this setting to the host.
      agentOrchestrator: const Value(true),
      agentHandoff: const Value(true),
      sortOrder: const Value(0),
    ),
  );
  const otherHosts = [
    ('Staging', 'staging.internal', 'deploy'),
    ('Build server', 'ci.internal', 'ci'),
    ('Raspberry Pi', 'pi.local', 'pi'),
    ('Home NAS', 'nas.local', 'admin'),
    ('Database replica', 'db-2.internal', 'ops'),
  ];
  for (final (index, (label, host, user)) in otherHosts.indexed) {
    await hostRepository.insert(
      HostsCompanion.insert(
        label: label,
        hostname: host,
        username: user,
        keyId: Value(keyId),
        sortOrder: Value(1 + index),
      ),
    );
  }

  await database
      .into(database.portForwards)
      .insert(
        PortForwardsCompanion.insert(
          name: _previewForwardName,
          hostId: terminalHostId,
          forwardType: 'local',
          localPort: 5173,
          remoteHost: '127.0.0.1',
          remotePort: _previewPort,
          autoStart: const Value(false),
        ),
      );

  final settings = SettingsService(database);
  await settings.setString(SettingKeys.themeMode, _themeMode);
  await settings.setInt(SettingKeys.terminalFontSize, 13);
  await settings.setBool(SettingKeys.terminalPathLinks, value: false);
  // The manager scene probes explicitly; background update timers add noise
  // while this capture flow navigates rapidly between routes.
  await settings.setBool(SettingKeys.agentUpdateNotifications, value: false);
  return terminalHostId;
}

String _placeholderPublicKeyFromPrivateKey(String privateKey) {
  final firstLine = privateKey
      .split('\n')
      .firstWhere(
        (line) => line.trim().isNotEmpty,
        orElse: () => 'release-workspace-key',
      );
  return 'ssh-ed25519 ${base64Encode(utf8.encode(firstLine))} release-workspace-key';
}

class _StoreScreenshotFlow extends ConsumerStatefulWidget {
  const _StoreScreenshotFlow({required this.terminalHostId});

  final int terminalHostId;

  @override
  ConsumerState<_StoreScreenshotFlow> createState() =>
      _StoreScreenshotFlowState();
}

class _StoreScreenshotFlowState extends ConsumerState<_StoreScreenshotFlow> {
  Future<void>? _flow;
  int? _connectionId;

  @override
  void initState() {
    super.initState();
    _flow = _runFlow();
  }

  @override
  void dispose() {
    unawaited(_flow?.catchError((_) {}));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const FluttyApp();

  Future<void> _runFlow() async {
    try {
      await _waitForApp();
      if (_videoDemoMode) {
        await _runVideoDemoFlow();
      } else if (_targetName == 'ios_duo') {
        await _runDuoScreenshotFlow();
      } else {
        await _runScreenshotFlow();
      }

      debugPrintSynchronously('STORE_SCREENSHOT_DONE');
      await ref.read(databaseProvider).close();
      exit(0);
    } on Object catch (error, stackTrace) {
      debugPrintSynchronously('STORE_SCREENSHOT_ERROR $error');
      debugPrintSynchronously('$stackTrace');
      await ref.read(databaseProvider).close();
      exit(1);
    }
  }

  Future<void> _runScreenshotFlow() async {
    if (_onMac) {
      await _macWindow.invokeMethod<void>('resize', {
        'width': _macWindowSize.width,
        'height': _macWindowSize.height,
      });
    }
    await _connect(widget.terminalHostId);
    await _ensureMuxReady();
    for (final (index, scene) in _sceneNames.indexed) {
      if (!_selectedScenes.split(',').contains(scene)) continue;
      await _showScene(scene);
      await _announce(scene: scene, index: index);
      await _leaveScene();
    }
  }

  String get _terminalRoute =>
      '/terminal/${widget.terminalHostId}?connectionId=$_connectionId';

  /// Drives the app to [scene] the way a person would: by opening windows,
  /// sheets and screens in the running app.
  Future<void> _showScene(String scene) async {
    switch (scene) {
      case 'chat':
        await _openWindow(_fixWindow);
        await _expandToolCalls();
      case 'approval':
        await _openWindow(_deployWindow);
      case 'handoff':
        await _openWindow(_reviewWindow);
      case 'windows':
        await _openWindow(_fixWindow);
        await _expandWindowList();
      case 'home':
        await _openWindow(_fixWindow);
        _go('/');
        await _waitForText('Continue where you left off');
      case 'preview':
        await _openPreview();
      case 'terminal':
        await _openWindow(_vimWindow);
        _go('$_terminalRoute&showKeyboard=1');
        await _settle(const Duration(seconds: 3));
      case 'trust':
        if (_onMac) {
          // Beside the sidebar, where a wide window has them.
          _go('/');
          await _tapText('Keys');
        } else {
          _go('/keys');
        }
        await _waitForText(_keyName);
      default:
        throw StateError('Unknown store scene $scene.');
    }
    await _settle(const Duration(seconds: 1));
  }

  /// Closes sheets, routes and the keyboard so the next scene starts clean.
  Future<void> _leaveScene() async {
    final navigator = appNavigatorKey.currentState;
    navigator?.popUntil((route) => route is PageRoute<void> || route.isFirst);
    await _hideKeyboard();
    _go('/');
    await _settle(const Duration(milliseconds: 800));
  }

  Future<void> _settle(Duration duration) => Future<void>.delayed(duration);

  /// Shows the MonkeyMux window list. Phones fold it into a bar; wide screens
  /// keep it beside the terminal.
  Future<void> _expandWindowList() async {
    _go(_terminalRoute);
    await _waitFor('The window list', () => _find(key: _windowBar));
    await _settle(const Duration(seconds: 1));
    final title = await _windowTitle(_deployWindow);
    if (_find(text: title) == null) await _tapAt(_find(key: _windowBar)!);
    await _waitForText(title);
    await _settle(const Duration(seconds: 1));
  }

  /// The title the app shows for a window of the workspace.
  Future<String> _windowTitle(String name) async {
    final session = ref
        .read(activeSessionsProvider.notifier)
        .getSession(_connectionId!)!;
    for (var attempt = 1; ; attempt += 1) {
      try {
        final windows = await ref
            .read(monkeyMuxServiceProvider)
            .listWindows(session, _muxSessionName);
        final window = windows.firstWhere((window) => window.name == name);
        return window.agentSessionDisplayTitle ?? name;
      } on TimeoutException {
        // A host that also runs simulators and builds can answer late.
        if (attempt == 5) rethrow;
      }
    }
  }

  /// The extra keys belong to the terminal; chats read better without them. A Mac
  /// has the keys already.
  Future<void> _showExtraKeys({required bool visible}) => ref
      .read(showKeyboardToolbarNotifierProvider.notifier)
      .setVisible(visible: visible);

  /// Opens the named MonkeyMux window by tapping its row.
  Future<void> _openWindow(String name) async {
    await _showExtraKeys(visible: name == _vimWindow && !_onMac);
    await _expandWindowList();
    final title = await _windowTitle(name);
    await _scrollTo(title);
    await _tapText(title);
    await _settle(const Duration(seconds: 4));
  }

  /// Opens the folded tool calls of a finished answer, and the first edit in
  /// them.
  Future<void> _expandToolCalls() async {
    await _tapAt(
      await _waitFor('The tool calls', () => _find(key: _toolCalls)),
    );
    await _settle(const Duration(seconds: 1));
  }

  /// Forwards the project's dev server and opens it in the in-app browser.
  Future<void> _openPreview() async {
    final session = ref
        .read(activeSessionsProvider.notifier)
        .getSession(_connectionId!)!;
    final database = ref.read(databaseProvider);
    final forward = await (database.select(
      database.portForwards,
    )..where((row) => row.name.equals(_previewForwardName))).getSingle();
    if (!session.isPortForwardActive(forward.id) &&
        !await session.startPortForward(forward)) {
      throw StateError('The dev server forward did not start.');
    }
    final tunnel = session.activeTunnels.firstWhere(
      (tunnel) => tunnel.portForwardId == forward.id,
    );
    unawaited(
      GoRouter.of(appNavigatorKey.currentContext!).pushNamed<void>(
        Routes.portForwardBrowser,
        extra: PortForwardBrowserLaunch(
          tabs: [
            PortForwardBrowserInitialTab(
              uri: buildPortForwardBrowserUriForBind(
                localHost: tunnel.browserHost!,
                localPort: tunnel.browserPort!,
              ),
              sourceUri: buildPortForwardBrowserUriForBind(
                localHost: tunnel.localHost,
                localPort: tunnel.localPort,
              ),
              title: forward.name,
            ),
          ],
        ),
      ),
    );
    await _settle(const Duration(seconds: 6));
  }

  /// Every visible label, keyed widget and tooltip on screen, in logical
  /// pixels, so the renderer can point at real widgets instead of fixed
  /// coordinates.
  Map<String, Object?> _collectMarks() {
    final view = WidgetsBinding.instance.platformDispatcher.views.first;
    final size = view.physicalSize / view.devicePixelRatio;
    final screen = Offset.zero & size;
    final texts = <List<Object>>[];
    final keys = <List<Object>>[];
    List<Object>? locate(Element element, String name) {
      final box = element.renderObject;
      if (box is! RenderBox || !box.hasSize || !box.attached) return null;
      final rect = MatrixUtils.transformRect(
        box.getTransformTo(null),
        Offset.zero & box.size,
      );
      if (!rect.overlaps(screen) || rect.isEmpty) return null;
      double round(double value) => (value * 10).roundToDouble() / 10;
      return [
        name,
        round(rect.left),
        round(rect.top),
        round(rect.width),
        round(rect.height),
      ];
    }

    void visit(Element element) {
      final widget = element.widget;
      final text = switch (widget) {
        RichText(:final text) => text.toPlainText(includePlaceholders: false),
        EditableText(:final controller) => controller.text,
        _ => '',
      }.trim();
      if (text.isNotEmpty) {
        final found = locate(element, text);
        if (found != null) texts.add(found);
      }
      final key = switch (widget) {
        Tooltip(:final message?) => 'tooltip:$message',
        Widget(key: ValueKey<String>(:final value)) => value,
        _ => null,
      };
      if (key != null) {
        final found = locate(element, key);
        if (found != null) keys.add(found);
      }
      if (element case StatefulElement(
        state: MonkeyTerminalViewState(:final globalCursorRect),
      )) {
        keys.add([
          'terminal-cursor',
          globalCursorRect.left,
          globalCursorRect.top,
          globalCursorRect.width,
          globalCursorRect.height,
        ]);
      }
      element.debugVisitOnstageChildren(visit);
    }

    WidgetsBinding.instance.rootElement?.debugVisitOnstageChildren(visit);
    return {
      'width': size.width,
      'height': size.height,
      'texts': texts,
      'keys': keys,
    };
  }

  /// The center of the frontmost widget on screen with this label or key.
  Offset? _find({String? text, String? key, bool contains = false}) {
    final wanted = text ?? key!;
    final marks = _collectMarks()[text == null ? 'keys' : 'texts']!;
    for (final [label, left, top, width, height]
        in (marks as List<List<Object>>).reversed) {
      if (contains ? (label as String).contains(wanted) : label == wanted) {
        return Offset(
          (left as double) + (width as double) / 2,
          (top as double) + (height as double) / 2,
        );
      }
    }
    return null;
  }

  Future<Offset> _waitFor(String what, Offset? Function() find) async {
    final deadline = DateTime.now().add(const Duration(seconds: 40));
    while (DateTime.now().isBefore(deadline)) {
      if (find() case final position?) return position;
      await _settle(const Duration(milliseconds: 250));
    }
    throw TimeoutException('$what never appeared on screen.');
  }

  Future<Offset> _waitForText(String text, {bool contains = false}) =>
      _waitFor('"$text"', () => _find(text: text, contains: contains));

  Future<void> _tapText(String text, {bool contains = false}) async =>
      _tapAt(await _waitForText(text, contains: contains));

  /// Taps through the normal gesture pipeline.
  Future<void> _tapAt(Offset position) async {
    final viewId =
        WidgetsBinding.instance.platformDispatcher.views.first.viewId;
    final pointer = _nextPointer += 1;
    if (_clipScene != null) {
      _showTouch(position);
      await _settle(const Duration(milliseconds: 250));
    }
    GestureBinding.instance.handlePointerEvent(
      PointerDownEvent(pointer: pointer, position: position, viewId: viewId),
    );
    await _settle(const Duration(milliseconds: 60));
    GestureBinding.instance.handlePointerEvent(
      PointerUpEvent(pointer: pointer, position: position, viewId: viewId),
    );
    _hit();
    await _settle(const Duration(milliseconds: 400));
  }

  /// Scrolls a list so that it shows [text]. The window list opens at the
  /// current window, and the extra keys or a propped-up iPhone Duo can leave it
  /// too little room for the others.
  Future<void> _scrollTo(String text) async {
    Element? found;
    void visit(Element element) {
      if (element.widget case RichText(text: final span)
          when span.toPlainText(includePlaceholders: false).trim() == text) {
        found = element;
      }
      element.debugVisitOnstageChildren(visit);
    }

    WidgetsBinding.instance.rootElement?.debugVisitOnstageChildren(visit);
    if (found case final row?) {
      await Scrollable.ensureVisible(row, alignment: 0.5);
      await _settle(const Duration(milliseconds: 300));
    }
  }

  /// Prints one capture request, preceded by the on-screen widget positions.
  Future<void> _announce({
    required String scene,
    required int index,
    String? pose,
  }) async {
    if (scene != 'terminal') FocusManager.instance.primaryFocus?.unfocus();
    await _settle(const Duration(milliseconds: 300));
    _sendMarks();
    final picture = _onMac ? await _drawMacWindow(scene) : null;
    debugPrintSynchronously(
      'STORE_SCREENSHOT_READY ${jsonEncode({'scene': scene, 'index': index + 1, 'pose': ?pose, 'picture': ?picture})}',
    );
    await Future<void>.delayed(_postReadyCaptureDelay);
  }

  /// Draws what the window shows into a file and returns its path. From outside,
  /// a capture would need the permission to record the screen, an unlocked Mac
  /// and a Retina display.
  Future<String> _drawMacWindow(String scene) async {
    final view = RendererBinding.instance.renderViews.first;
    final density = view.flutterView.devicePixelRatio;
    final size = view.size * _macScale;
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder)
      ..drawImage(
        await (view.debugLayer! as OffsetLayer).toImage(
          Offset.zero & (view.size * density),
          pixelRatio: _macScale / density,
        ),
        Offset.zero,
        Paint(),
      );
    // Web pages are not Flutter's, so they come as pictures of their own.
    final pages = await _macWindow.invokeListMethod<Map<Object?, Object?>>(
      'webPages',
      {'scale': _macScale},
    );
    for (final page in pages!) {
      final picture = await decodeImageFromList(page['png']! as Uint8List);
      canvas.drawImageRect(
        picture,
        Offset.zero & Size(picture.width.toDouble(), picture.height.toDouble()),
        Rect.fromLTWH(
          (page['x']! as double) * _macScale,
          (page['y']! as double) * _macScale,
          (page['width']! as double) * _macScale,
          (page['height']! as double) * _macScale,
        ),
        Paint()..filterQuality = FilterQuality.high,
      );
    }
    final window = await recorder.endRecording().toImage(
      size.width.round(),
      size.height.round(),
    );
    final data = await window.toByteData(format: ui.ImageByteFormat.png);
    final file = File('${Directory.systemTemp.path}/$scene.png');
    await file.writeAsBytes(data!.buffer.asUint8List());
    return file.path;
  }

  /// Prints the on-screen widget positions. Logs cut long lines, so they travel
  /// in numbered parts.
  void _sendMarks() {
    final data = base64Encode(
      gzip.encode(utf8.encode(jsonEncode(_collectMarks()))),
    );
    const chunk = 600;
    final count = (data.length / chunk).ceil();
    for (var part = 0; part < count; part += 1) {
      final end = (part + 1) * chunk;
      debugPrintSynchronously(
        'STORE_SCREENSHOT_MARKS ${jsonEncode({'part': part, 'of': count, 'data': data.substring(part * chunk, end > data.length ? data.length : end)})}',
      );
    }
  }

  /// Captures the iPhone Duo set, grouped by pose so the hinge moves as
  /// little as possible.
  Future<void> _runDuoScreenshotFlow() async {
    await _connect(widget.terminalHostId);
    await _ensureMuxReady();
    final scenes = _duoPoseByScene.keys.toList(growable: false);
    for (final pose in _DuoPose.values) {
      for (final (index, scene) in scenes.indexed) {
        if (_duoPoseByScene[scene] != pose) continue;
        if (!_selectedScenes.split(',').contains(scene)) continue;
        await _setDuoPose(pose);
        await _showScene(scene);
        // Navigating can rebuild the window, and the hinge or rotation can
        // still change after the pose was first reached.
        await _setDuoPose(pose);
        await _announce(scene: scene, index: index, pose: pose.name);
        await _leaveScene();
      }
    }
  }

  /// Asks the capture driver to move the hinge, then waits until the app's
  /// window holds that pose. The driver sets one of Device Hub's presets;
  /// when the window comes out turned the wrong way, this asks it to rotate
  /// as well.
  Future<void> _setDuoPose(_DuoPose pose) async {
    if (_duoPoseReached(pose)) return;
    debugPrintSynchronously(
      'STORE_SCREENSHOT_POSE ${jsonEncode({'pose': pose.name})}',
    );
    final deadline = DateTime.now().add(const Duration(seconds: 60));
    var nextRotation = DateTime.now().add(const Duration(seconds: 5));
    var rotations = 0;
    DateTime? reachedAt;
    var description = '';
    while (true) {
      final now = DateTime.now();
      final current = _duoWindowDescription();
      if (current != description) {
        description = current;
        debugPrintSynchronously('iPhone Duo $description');
      }
      // Device Hub's presets sweep the hinge, and opening moves the app to the
      // inner display, so the window can pass through the pose on the way.
      if (_duoPoseReached(pose)) {
        reachedAt ??= now;
        if (now.difference(reachedAt) >= const Duration(seconds: 3)) return;
      } else {
        reachedAt = null;
      }
      if (now.isAfter(deadline)) {
        throw TimeoutException(
          'iPhone Duo did not hold the ${pose.name} pose: $description',
        );
      }
      final window = _duoMediaQuery()?.size;
      final turned =
          window != null &&
          (window.width - pose.window.height).abs() < 1 &&
          (window.height - pose.window.width).abs() < 1;
      if (turned && now.isAfter(nextRotation)) {
        // Upside down is unsupported on iPhone, so three turns cover any start.
        if (rotations == 3) {
          throw StateError(
            'iPhone Duo stayed turned after three rotations: $description',
          );
        }
        rotations += 1;
        debugPrintSynchronously(
          'STORE_SCREENSHOT_POSE ${jsonEncode({'rotate': true})}',
        );
        nextRotation = now.add(const Duration(seconds: 5));
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
  }

  bool _duoPoseReached(_DuoPose pose) {
    final mediaQuery = _duoMediaQuery();
    if (mediaQuery == null) return false;
    final window = mediaQuery.size;
    if ((window.width - pose.window.width).abs() >= 1 ||
        (window.height - pose.window.height).abs() >= 1) {
      return false;
    }
    return resolveDisplayFold(mediaQuery)?.axis == pose.foldAxis;
  }

  // Read below PlatformDisplayFeaturesMediaQuery, which adds the fold the
  // iPhone Duo reports outside the engine.
  MediaQueryData? _duoMediaQuery() => appNavigatorKey.currentContext
      ?.getInheritedWidgetOfExactType<MediaQuery>()
      ?.data;

  String _duoWindowDescription() {
    final mediaQuery = _duoMediaQuery();
    if (mediaQuery == null) return 'no window';
    final fold = resolveDisplayFold(mediaQuery);
    final features = [
      for (final feature in mediaQuery.displayFeatures)
        '${feature.type.name} ${feature.state.name}',
    ];
    return 'window ${mediaQuery.size}, fold ${fold?.axis.name ?? 'none'} '
        '$features';
  }

  Future<void> _runVideoDemoFlow() async {
    final terminalHostId = widget.terminalHostId;
    await _connect(terminalHostId);
    // The slower iOS simulator can lag on MonkeyMux control-channel setup; wait
    // for windows to enumerate so the switcher renders and window selection
    // never stalls the recorded flow.
    await _ensureMuxReady();

    // The video briefly leaves the terminal route between native and CLI
    // windows. Keep its control observer alive while the capture driver is
    // still issuing commands, even when no terminal widget is subscribed.
    final session = ref
        .read(activeSessionsProvider.notifier)
        .getSession(_connectionId!)!;
    final subscription = ref
        .read(monkeyMuxServiceProvider)
        .watchWindowChanges(session, _muxSessionName)
        .listen((_) {});
    try {
      await _runVideoDemoScenes();
    } finally {
      await subscription.cancel();
    }
  }

  /// Must match VIDEO_SCENES in scripts/store_media.py, which also says how long
  /// each scene is in the videos and on which beat of the music its last tap
  /// lands. Only the clips reach the videos, so the app can take its time to
  /// load things between them.
  Future<void> _runVideoDemoScenes() async {
    final deploy = await _windowTitle(_deployWindow);
    await _openWindow(_fixWindow);
    await _syncRecording();

    await _clip('chat', () async {
      await _settle(const Duration(milliseconds: 1500));
      _beat('asked');
      await _settle(const Duration(milliseconds: 1500));
      await _tapAt(_find(key: _toolCalls)!);
      _beat('fixed');
      await _settle(const Duration(milliseconds: 3000));
    });

    await _openWindow(_reviewWindow);
    await _clip('handoff', () async {
      await _settle(const Duration(milliseconds: 800));
      _beat('passed');
      await _settle(const Duration(milliseconds: 2400));
      await _tapAt(_find(key: _handedOff, contains: true)!);
      await _settle(const Duration(milliseconds: 1500));
    });
    appNavigatorKey.currentState!.pop();
    await _settle(const Duration(seconds: 1));

    // From the last chat, the list would open without the one that waits.
    await _openWindow(_fixWindow);
    await _clip('windows', () async {
      await _settle(const Duration(milliseconds: 800));
      // Phones fold the list into a bar, as in _expandWindowList.
      if (_find(text: deploy) == null) await _tapAt(_find(key: _windowBar)!);
      _beat('list');
      await _settle(const Duration(milliseconds: 2200));
      await _tapText(deploy);
      await _settle(const Duration(milliseconds: 800));
    });

    await _waitForText('Yes');
    await _settle(const Duration(seconds: 3));
    await _clip('approval', () async {
      await _settle(const Duration(milliseconds: 1400));
      _beat('asked');
      await _settle(const Duration(milliseconds: 2900));
      await _tapText('Yes');
      _beat('shipped');
      await _settle(const Duration(milliseconds: 2400));
    });

    await _openWindow(_vimWindow);
    _go('$_terminalRoute&showKeyboard=1');
    await _settle(const Duration(seconds: 3));
    final terminal = _terminalOnScreen();
    await _clip('terminal', () async {
      await _settle(const Duration(milliseconds: 1400));
      _beat('stuck');
      await _settle(const Duration(milliseconds: 1500));
      await _tapText('Esc');
      for (final key in [':', 'q', '!']) {
        terminal.textInput(key);
        await _settle(const Duration(milliseconds: 240));
      }
      terminal.keyInput(TerminalKey.enter);
      _hit();
      await _settle(const Duration(milliseconds: 400));
      _beat('free');
      await _settle(const Duration(milliseconds: 2200));
    });
    await _leaveScene();

    await _openPreview();
    await _clip('preview', () async {
      await _settle(const Duration(milliseconds: 1800));
      _beat('fixed');
      await _settle(const Duration(milliseconds: 3400));
    });
    // Recorders write a frame when the next one comes, so without another one
    // the video would lack the page.
    await _leaveScene();
  }

  /// Flashes a color the app never shows and says so, which tells how far the
  /// clock of the recording is from the app's messages.
  Future<void> _syncRecording() async {
    debugPrintSynchronously('STORE_SCREENSHOT_ROLL');
    await _settle(const Duration(seconds: 4));
    final flash = OverlayEntry(
      builder: (_) => const ColoredBox(color: Color(0xFFFF00FF)),
    );
    appNavigatorKey.currentState!.overlay!.insert(flash);
    await WidgetsBinding.instance.endOfFrame;
    debugPrintSynchronously('STORE_SCREENSHOT_SYNC');
    await _settle(const Duration(milliseconds: 600));
    flash.remove();
    await _settle(const Duration(seconds: 1));
  }

  Terminal _terminalOnScreen() {
    Terminal? found;
    void visit(Element element) {
      final widget = element.widget;
      if (widget is MonkeyTerminalView) found = widget.terminal;
      element.debugVisitOnstageChildren(visit);
    }

    WidgetsBinding.instance.rootElement?.debugVisitOnstageChildren(visit);
    return found ?? (throw StateError('No terminal is on screen.'));
  }

  String? _clipScene;

  /// Tells the recorder what it can use: from the first marker to the second.
  Future<void> _clip(String scene, Future<void> Function() action) async {
    debugPrintSynchronously(
      'STORE_SCREENSHOT_READY ${jsonEncode({'scene': scene})}',
    );
    _clipScene = scene;
    await action();
    _clipScene = null;
    debugPrintSynchronously(
      'STORE_SCREENSHOT_CUT ${jsonEncode({'scene': scene})}',
    );
  }

  /// Says that the screen is ready for the notes the renderer has for [name].
  void _beat(String name) {
    _sendMarks();
    debugPrintSynchronously(
      'STORE_SCREENSHOT_BEAT ${jsonEncode({'scene': _clipScene, 'beat': name})}',
    );
  }

  /// Says that something was pressed, which ends the notes of the last beat.
  void _hit() {
    if (_clipScene case final scene?) {
      debugPrintSynchronously(
        'STORE_SCREENSHOT_HIT ${jsonEncode({'scene': scene})}',
      );
    }
  }

  /// Shows viewers of a video where the app was tapped.
  void _showTouch(Offset position) {
    const size = 44.0;
    final entry = OverlayEntry(
      builder: (_) => Positioned(
        left: position.dx - size / 2,
        top: position.dy - size / 2,
        child: IgnorePointer(
          child: Container(
            width: size,
            height: size,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: const Color(0x66FFFFFF),
              border: Border.all(color: const Color(0xB3FFFFFF), width: 2),
            ),
          ),
        ),
      ),
    );
    appNavigatorKey.currentState!.overlay!.insert(entry);
    unawaited(
      _settle(const Duration(milliseconds: 450)).then((_) => entry.remove()),
    );
  }

  /// Polls MonkeyMux until its windows enumerate so the window switcher and
  /// programmatic window selection are both ready before the flow relies on
  /// them. Bounded so a stalled control channel can never hang the recording.
  Future<void> _ensureMuxReady() async {
    final session = ref
        .read(activeSessionsProvider.notifier)
        .getSession(_connectionId!);
    if (session == null) {
      throw StateError('SSH session not available for store demo.');
    }
    final muxService = ref.read(monkeyMuxServiceProvider);
    final deadline = DateTime.now().add(const Duration(seconds: 30));
    var windowCount = 0;
    var missing = _requiredWindows;
    String? lastError;
    while (DateTime.now().isBefore(deadline)) {
      try {
        final windows = await muxService
            .listWindows(session, _muxSessionName)
            .timeout(const Duration(seconds: 8));
        final names = windows.map((window) => window.name).toSet();
        windowCount = windows.length;
        missing = _requiredWindows.difference(names);
        if (names.containsAll(_requiredWindows)) {
          await Future<void>.delayed(const Duration(milliseconds: 400));
          return;
        }
      } on Object catch (error) {
        // Installer messages contain fixed text and platform/exit-status values.
        // Other exceptions may contain remote content, so report only their type.
        lastError = error is MonkeyMuxInstallException
            ? error.message
            : error.runtimeType.toString();
        // Keep polling until the deadline; transient control-channel errors are
        // expected while the session is still warming up.
      }
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    throw TimeoutException(
      'MonkeyMux windows did not become ready. '
      'count=$windowCount missing=${missing.join(",")} error=$lastError',
    );
  }

  Future<void> _hideKeyboard() async {
    FocusManager.instance.primaryFocus?.unfocus();
    await SystemChannels.textInput.invokeMethod<void>('TextInput.hide');
    await Future<void>.delayed(const Duration(milliseconds: 450));
  }

  var _nextPointer = 900;

  Future<void> _connect(int terminalHostId) async {
    if (_connectionId != null) {
      return;
    }
    final result = await ref
        .read(activeSessionsProvider.notifier)
        .connect(terminalHostId);
    if (!result.success || result.connectionId == null) {
      throw StateError(result.error ?? 'SSH connection did not open.');
    }
    _connectionId = result.connectionId;
  }

  Future<void> _waitForApp() async {
    while (appNavigatorKey.currentContext == null) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    await Future<void>.delayed(const Duration(seconds: 2));
  }

  void _go(String location) {
    final context = appNavigatorKey.currentContext;
    if (context == null) {
      throw StateError('Navigator context is unavailable.');
    }
    GoRouter.of(context).go(location);
  }
}
