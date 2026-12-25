import 'dart:async';
import 'dart:convert';

import 'package:dartssh2/dartssh2.dart';
import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/data/repositories/host_repository.dart';
import 'package:monkeyssh/data/repositories/port_forward_repository.dart';
import 'package:monkeyssh/domain/models/monetization.dart';
import 'package:monkeyssh/domain/services/monetization_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/domain/services/ssh_exec_queue.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/domain/services/terminal_wake_lock_service.dart';
import 'package:monkeyssh/domain/services/tmux_service.dart';
import 'package:monkeyssh/presentation/screens/terminal_screen.dart';

import '../../helpers/mock_ssh_exec_session.dart';
import '../../helpers/mocks.dart';
import '../../helpers/test_fixtures.dart';

class _AlwaysEnabledWakeLockNotifier extends BooleanSettingsNotifier {
  _AlwaysEnabledWakeLockNotifier()
    : super(SettingKeys.terminalWakeLock, defaultValue: true);

  @override
  bool build() => true;
}

class _AlwaysEnabledSharedClipboardNotifier extends BooleanSettingsNotifier {
  _AlwaysEnabledSharedClipboardNotifier()
    : super(SettingKeys.sharedClipboard, defaultValue: true);

  @override
  bool build() => true;
}

class _FakeWakeLockService extends TerminalWakeLockService {
  final List<bool> states = <bool>[];
  bool isHeld = false;

  @override
  Future<void> setOwnerActive(int ownerId, {required bool active}) async {
    isHeld = active;
    states.add(active);
  }

  @override
  Future<void> releaseOwner(int ownerId) async {
    isHeld = false;
    states.add(false);
  }
}

class _ControllableActiveSessionsNotifier extends ActiveSessionsNotifier {
  _ControllableActiveSessionsNotifier({
    Map<int, SshSession>? initialSessions,
    this.onConnect,
  }) : _sessions = Map<int, SshSession>.of(initialSessions ?? const {});

  final Map<int, SshSession> _sessions;
  final Future<SshSession?> Function(int hostId, bool forceNew)? onConnect;
  final List<int> connectedHostIds = <int>[];
  final List<int> disconnectedConnectionIds = <int>[];

  @override
  Map<int, SshConnectionState> build() => <int, SshConnectionState>{
    for (final id in _sessions.keys) id: SshConnectionState.connected,
  };

  void addLiveSession(SshSession session) {
    _sessions[session.connectionId] = session;
    state = {...state, session.connectionId: SshConnectionState.connected};
  }

  void dropSession(int connectionId) {
    _sessions.remove(connectionId);
    state = {...state}..remove(connectionId);
  }

  @override
  SshSession? getSession(int connectionId) => _sessions[connectionId];

  @override
  SshConnectionState getState(int connectionId) =>
      state[connectionId] ?? SshConnectionState.disconnected;

  @override
  Future<void> syncBackgroundStatus() async {}

  @override
  Future<void> waitForResumeLivenessProbe({
    required int hostId,
    int? connectionId,
  }) async {}

  @override
  Future<SshConnectionResult> connect(
    int hostId, {
    SshConnectionCancellationToken? cancellationToken,
    bool forceNew = false,
    bool useHostThemeOverrides = true,
  }) async {
    connectedHostIds.add(hostId);
    if (onConnect != null) {
      final session = await onConnect!(hostId, forceNew);
      if (session != null) {
        addLiveSession(session);
        return SshConnectionResult(
          success: true,
          connectionId: session.connectionId,
        );
      }
    }
    return const SshConnectionResult(success: false, error: 'Not stubbed');
  }

  @override
  Future<void> disconnect(int connectionId) async {
    disconnectedConnectionIds.add(connectionId);
    final session = _sessions.remove(connectionId);
    state = {...state}..remove(connectionId);
    await session?.close();
  }

  @override
  Future<void> handleUnexpectedDisconnect(
    int connectionId, {
    String? message,
  }) async {
    _sessions.remove(connectionId);
    state = {...state}..remove(connectionId);
  }
}

({
  SshSession session,
  MockSshClient client,
  MockSSHSession shell,
  StreamController<Uint8List> stdout,
  StreamController<Uint8List> stdin,
  Completer<void> done,
  List<String> writtenCommands,
})
_makeSession({
  required int connectionId,
  required int hostId,
  Future<SSHSession> Function(SSHSession shell)? shellBuilder,
  Future<SSHSession> Function(String command)? execBuilder,
}) {
  final client = MockSshClient();
  final shell = MockSSHSession();
  // Closed by each test's teardown via the returned bundle.
  // ignore: close_sinks
  final stdout = StreamController<Uint8List>.broadcast();
  // ignore: close_sinks
  final stderr = StreamController<Uint8List>.broadcast();
  // ignore: close_sinks
  final stdin = StreamController<Uint8List>();
  final done = Completer<void>();
  final writtenCommands = <String>[];
  stdin.stream.listen((bytes) {
    writtenCommands.add(utf8.decode(bytes, allowMalformed: true));
  });

  when(() => client.done).thenAnswer((_) => done.future);
  when(() => client.isClosed).thenReturn(false);
  when(client.close).thenAnswer((_) async {
    if (!done.isCompleted) done.complete();
  });
  when(client.disconnect).thenAnswer((_) async {
    if (!done.isCompleted) done.complete();
  });
  when(() => shell.stdout).thenAnswer((_) => stdout.stream);
  when(() => shell.stderr).thenAnswer((_) => stderr.stream);
  when(() => shell.stdin).thenReturn(stdin.sink);
  when(() => shell.done).thenAnswer((_) => done.future);
  when(() => shell.resizeTerminal(any(), any(), any(), any())).thenReturn(null);
  when(shell.close).thenReturn(null);
  Future<SSHSession> openShell() =>
      shellBuilder != null ? shellBuilder(shell) : Future.value(shell);
  when(
    () => client.shell(
      pty: any(named: 'pty'),
      environment: any(named: 'environment'),
    ),
  ).thenAnswer((_) => openShell());
  when(
    () => client.execute(
      any(),
      cancelled: any(named: 'cancelled'),
      pty: any(named: 'pty'),
      environment: any(named: 'environment'),
    ),
  ).thenAnswer((invocation) {
    final cmd = invocation.positionalArguments.first as String;
    final pty = invocation.namedArguments[#pty];
    if (pty != null) return openShell();
    if (execBuilder != null) {
      return execBuilder(cmd);
    }
    return Future.value(execOutput(''));
  });

  final session = SshSession(
    connectionId: connectionId,
    hostId: hostId,
    client: client,
    config: SshConnectionConfig(
      hostname: 'host-$hostId.example.com',
      port: 22,
      username: 'dev',
    ),
  );
  return (
    session: session,
    client: client,
    shell: shell,
    stdout: stdout,
    stdin: stdin,
    done: done,
    writtenCommands: writtenCommands,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const backgroundChannel = MethodChannel(
    'xyz.depollsoft.monkeyssh/background_ssh',
  );
  final freeState = MonetizationState.initial(debugUnlockAvailable: false);

  late AppDatabase db;
  late MockHostRepository hostRepo;
  late MockPortForwardRepository portForwardRepo;
  late MockMonetizationService monetizationService;

  setUpAll(() {
    registerFallbackValue(const SSHPtyConfig());
    registerFallbackValue(MonetizationFeature.agentManagement);
  });

  setUp(() {
    resetQueuedSshExecsForTesting();
    db = AppDatabase.forTesting(NativeDatabase.memory());
    hostRepo = MockHostRepository();
    portForwardRepo = MockPortForwardRepository();
    monetizationService = MockMonetizationService();
    when(() => monetizationService.currentState).thenReturn(freeState);
    when(() => monetizationService.canUseFeature(any()))
        .thenAnswer((_) async => false);
    when(() => portForwardRepo.getByHostId(any()))
        .thenAnswer((_) async => const <PortForward>[]);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(backgroundChannel, (_) async => null);
  });

  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(backgroundChannel, null);
    await db.close();
  });

  Future<void> pumpTerminal(
    WidgetTester tester,
    ActiveSessionsNotifier notifier,
    TerminalScreen screen,
  ) => tester.pumpWidget(
    ProviderScope(
      overrides: [
        databaseProvider.overrideWithValue(db),
        hostRepositoryProvider.overrideWithValue(hostRepo),
        portForwardRepositoryProvider.overrideWithValue(portForwardRepo),
        monetizationServiceProvider.overrideWithValue(monetizationService),
        monetizationStateProvider.overrideWith(
          (ref) => Stream.value(freeState),
        ),
        sharedClipboardProvider.overrideWith((ref) => Future.value(false)),
        activeSessionsProvider.overrideWith(() => notifier),
      ],
      child: MaterialApp(home: screen),
    ),
  );

  testWidgets(
    'Bug #2: stale notification connectionId belonging to host B never attaches to host B and connects to host A instead',
    (tester) async {
      final hostA = testHost(id: 10, label: 'host-a');
      when(() => hostRepo.getById(10)).thenAnswer((_) async => hostA);
      when(() => hostRepo.updateLastConnected(10))
          .thenAnswer((_) async => true);

      var hostBShellCalls = 0;
      var hostAShellCalls = 0;
      final hostBSession = _makeSession(
        connectionId: 1,
        hostId: 20,
        shellBuilder: (_) async {
          hostBShellCalls++;
          return MockSSHSession();
        },
      );
      final hostASession = _makeSession(
        connectionId: 2,
        hostId: 10,
        shellBuilder: (shell) async {
          hostAShellCalls++;
          return shell;
        },
      );

      final notifier = _ControllableActiveSessionsNotifier(
        initialSessions: {1: hostBSession.session},
        onConnect: (hostId, forceNew) async => hostASession.session,
      );

      await pumpTerminal(
        tester,
        notifier,
        const TerminalScreen(
          hostId: 10,
          connectionId: 1,
          openedFromNotification: true,
        ),
      );
      await tester.pumpAndSettle();

      expect(hostBShellCalls, 0);
      expect(notifier.connectedHostIds, [10]);
      expect(hostAShellCalls, 1);

      await tester.pumpWidget(const SizedBox.shrink());
      await hostBSession.stdout.close();
      await hostBSession.stdin.close();
      await hostASession.stdout.close();
      await hostASession.stdin.close();
    },
  );

  testWidgets(
    'Bug #6: background disconnect during fresh shell startup clears _isConnecting and reconnects on resume',
    (tester) async {
      final host = testHost(id: 11, label: 'startup-bg');
      when(() => hostRepo.getById(11)).thenAnswer((_) async => host);
      when(() => hostRepo.updateLastConnected(11))
          .thenAnswer((_) async => true);

      final firstShellGate = Completer<SSHSession>();
      final first = _makeSession(
        connectionId: 101,
        hostId: 11,
        shellBuilder: (_) => firstShellGate.future,
      );
      final second = _makeSession(connectionId: 102, hostId: 11);
      var connectAttempts = 0;

      final notifier = _ControllableActiveSessionsNotifier(
        onConnect: (hostId, forceNew) async {
          connectAttempts++;
          return connectAttempts == 1 ? first.session : second.session;
        },
      );

      await pumpTerminal(tester, notifier, const TerminalScreen(hostId: 11));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(connectAttempts, 1);

      // App goes to background while fresh shell startup is still in flight.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();

      // Connection drops while backgrounded, and the pending getShell resolves
      // after the session is gone.
      notifier.dropSession(101);
      firstShellGate.complete(first.shell);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // Resuming must trigger automatic reconnect rather than staying stuck in
      // `_isConnecting == true`.
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(connectAttempts, 2);
      expect(find.byType(CircularProgressIndicator), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
      await first.stdout.close();
      await first.stdin.close();
      await second.stdout.close();
      await second.stdin.close();
    },
  );

  testWidgets(
    'Bug #7: cancelling during _openShell disconnects the new session and skips auto-forwards and auto-connect',
    (tester) async {
      final host = testHost(
        id: 12,
        label: 'cancel-shell',
        autoConnectCommand: 'echo SHOULD_NOT_RUN',
      );
      when(() => hostRepo.getById(12)).thenAnswer((_) async => host);
      when(() => hostRepo.updateLastConnected(12))
          .thenAnswer((_) async => true);
      var portForwardLookupCount = 0;
      when(() => portForwardRepo.getByHostId(12)).thenAnswer((_) async {
        portForwardLookupCount++;
        return const <PortForward>[];
      });

      final shellGate = Completer<SSHSession>();
      final sessionBundle = _makeSession(
        connectionId: 201,
        hostId: 12,
        shellBuilder: (_) => shellGate.future,
      );

      final notifier = _ControllableActiveSessionsNotifier(
        onConnect: (hostId, forceNew) async => sessionBundle.session,
      );

      await pumpTerminal(tester, notifier, const TerminalScreen(hostId: 12));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // Cancel while _openShell is awaiting session.getShell(...).
      expect(find.text('Cancel'), findsOneWidget);
      await tester.tap(find.text('Cancel'));
      await tester.pump();

      // Now let getShell complete after Cancel already won.
      shellGate.complete(sessionBundle.shell);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(notifier.disconnectedConnectionIds, contains(201));
      expect(portForwardLookupCount, 0);
      expect(
        sessionBundle.writtenCommands.join(),
        isNot(contains('SHOULD_NOT_RUN')),
      );
      expect(find.text('Connection cancelled'), findsOneWidget);

      await tester.pumpWidget(const SizedBox.shrink());
      await sessionBundle.stdout.close();
      await sessionBundle.stdin.close();
    },
  );

  testWidgets(
    'Perf #2: covering TerminalScreen with an opaque route deactivates wake lock and pauses remote clipboard polling',
    (tester) async {
      final host = testHost(id: 13, label: 'covered-screen');
      when(() => hostRepo.getById(13)).thenAnswer((_) async => host);
      when(() => hostRepo.updateLastConnected(13))
          .thenAnswer((_) async => true);

      var clipboardReadExecs = 0;
      final sessionBundle = _makeSession(
        connectionId: 301,
        hostId: 13,
        execBuilder: (command) async {
          if (command.contains('flutty_clipboard_data')) {
            clipboardReadExecs++;
          }
          return execOutput(
            command.contains('pbpaste')
                ? base64Encode(utf8.encode('remote-clip'))
                : '',
          );
        },
      );
      sessionBundle.session.getOrCreateTerminal();

      final mockTmuxService = MockTmuxService();
      when(
        () => mockTmuxService.foregroundSessionNameOrThrow(
          sessionBundle.session,
          extraFlags: any(named: 'extraFlags'),
        ),
      ).thenAnswer((_) async => null);

      final wakeLock = _FakeWakeLockService();
      final notifier = _ControllableActiveSessionsNotifier(
        initialSessions: {301: sessionBundle.session},
      );
      final navigatorKey = GlobalKey<NavigatorState>();

      final clipboardTimers = <Timer>[];
      await runZoned(
        () => tester.pumpWidget(
          ProviderScope(
            overrides: [
              databaseProvider.overrideWithValue(db),
              hostRepositoryProvider.overrideWithValue(hostRepo),
              portForwardRepositoryProvider.overrideWithValue(portForwardRepo),
              monetizationServiceProvider.overrideWithValue(
                monetizationService,
              ),
              monetizationStateProvider.overrideWith(
                (ref) => Stream.value(freeState),
              ),
              tmuxServiceProvider.overrideWithValue(mockTmuxService),
              terminalWakeLockServiceProvider.overrideWithValue(wakeLock),
              terminalWakeLockNotifierProvider.overrideWith(
                _AlwaysEnabledWakeLockNotifier.new,
              ),
              sharedClipboardProvider.overrideWith((ref) => Future.value(true)),
              sharedClipboardNotifierProvider.overrideWith(
                _AlwaysEnabledSharedClipboardNotifier.new,
              ),
              sharedClipboardLocalReadProvider.overrideWith(
                (ref) => Future.value(false),
              ),
              activeSessionsProvider.overrideWith(() => notifier),
            ],
            child: MaterialApp(
              navigatorKey: navigatorKey,
              home: const TerminalScreen(hostId: 13, connectionId: 301),
            ),
          ),
        ),
        zoneSpecification: ZoneSpecification(
          createPeriodicTimer: (self, parent, zone, period, callback) {
            final timer = parent.createPeriodicTimer(zone, period, callback);
            if (period == const Duration(seconds: 1)) {
              clipboardTimers.add(timer);
            }
            return timer;
          },
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(wakeLock.isHeld, isTrue);
      final initialReads = clipboardReadExecs;
      expect(initialReads, greaterThanOrEqualTo(1));

      // Verify remote clipboard polling actually ticks while visible.
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(milliseconds: 100));
      expect(clipboardReadExecs, greaterThan(initialReads));
      expect(clipboardTimers.any((timer) => timer.isActive), isTrue);

      // Push an opaque route on top of TerminalScreen.
      unawaited(
        navigatorKey.currentState!.push<void>(
          MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('Opaque Overlay')),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Opaque Overlay'), findsOneWidget);
      expect(wakeLock.isHeld, isFalse);
      expect(clipboardTimers.any((timer) => timer.isActive), isFalse);

      final readsWhileCovered = clipboardReadExecs;
      // Advance well beyond the remote clipboard poll interval while covered.
      await tester.pump(const Duration(seconds: 8));
      expect(clipboardReadExecs, readsWhileCovered);

      // Popping the opaque route restores wake lock and resumes clipboard sync.
      navigatorKey.currentState!.pop();
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 100));

      expect(wakeLock.isHeld, isTrue);
      expect(clipboardReadExecs, greaterThan(readsWhileCovered));
      final readsAfterReturn = clipboardReadExecs;
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(milliseconds: 100));
      expect(clipboardReadExecs, greaterThan(readsAfterReturn));

      await tester.pumpWidget(const SizedBox.shrink());
      await sessionBundle.stdout.close();
      await sessionBundle.stdin.close();
    },
  );
}
