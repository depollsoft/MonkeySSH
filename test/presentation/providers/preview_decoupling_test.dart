import 'dart:async';

import 'package:dartssh2/dartssh2.dart';
import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/data/repositories/host_repository.dart';
import 'package:monkeyssh/data/repositories/key_repository.dart';
import 'package:monkeyssh/data/repositories/known_hosts_repository.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/monetization.dart';
import 'package:monkeyssh/domain/models/terminal_themes.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/monetization_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/domain/services/terminal_theme_service.dart';
import 'package:monkeyssh/presentation/providers/connection_attention_provider.dart';
import 'package:monkeyssh/presentation/providers/entity_list_providers.dart';
import 'package:monkeyssh/presentation/providers/host_row_providers.dart';
import 'package:monkeyssh/presentation/widgets/connection_viewer.dart';

import '../../support/fake_acp_session_manager.dart';

class _MockHostRepository extends Mock implements HostRepository {}

class _MockKeyRepository extends Mock implements KeyRepository {}

class _MockKnownHostsRepository extends Mock implements KnownHostsRepository {}

class _MockSshClient extends Mock implements SSHClient {}

class _MockMonetizationService extends Mock implements MonetizationService {}

class _StaticTerminalThemeSettingsNotifier
    extends TerminalThemeSettingsNotifier {
  @override
  TerminalThemeSettings build() => const TerminalThemeSettings(
    lightThemeId: 'default-light',
    darkThemeId: 'default-dark',
  );
}

class _FakeSshService extends SshService {
  _FakeSshService({
    required super.hostRepository,
    required super.keyRepository,
    required super.knownHostsRepository,
  });

  final Map<int, SshSession> _sessions = {};
  int _nextId = 1;

  @override
  Map<int, SshSession> get sessions => Map.unmodifiable(_sessions);

  @override
  Iterable<SshSession> get allSessions => _sessions.values;

  @override
  SshSession? getSession(int connectionId) => _sessions[connectionId];

  @override
  Future<SshConnectionResult> connectToHost(
    int hostId, {
    ConnectionProgressCallback? onProgress,
    bool useHostThemeOverrides = true,
    SshConnectionCancellationToken? cancellationToken,
  }) async {
    final connectionId = _nextId++;
    final client = _MockSshClient();
    final done = Completer<void>();
    when(() => client.done).thenAnswer((_) => done.future);
    when(() => client.isClosed).thenReturn(false);
    when(client.close).thenAnswer((_) async {
      if (!done.isCompleted) done.complete();
    });
    when(client.disconnect).thenAnswer((_) async {
      if (!done.isCompleted) done.complete();
    });
    final session = SshSession(
      connectionId: connectionId,
      hostId: hostId,
      client: client,
      config: SshConnectionConfig(
        hostname: 'host-$hostId.example.com',
        port: 22,
        username: 'user',
      ),
    );
    _sessions[connectionId] = session;
    return SshConnectionResult(success: true, connectionId: connectionId);
  }

  @override
  Future<void> disconnect(int connectionId) async {
    final session = _sessions.remove(connectionId);
    await session?.close();
  }

  @override
  Future<void> disconnectAll() async {
    final active = _sessions.values.toList(growable: false);
    _sessions.clear();
    for (final session in active) {
      await session.close();
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const backgroundChannel = MethodChannel(
    'xyz.depollsoft.monkeyssh/background_ssh',
  );

  setUp(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(backgroundChannel, (_) async => null);
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(backgroundChannel, null);
  });

  test('preview refreshes emit 0 recomputations for waitingOnYouProvider, connectionAttemptProvider, and idle activeConnectionProvider', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final monetizationService = _MockMonetizationService();
    final freeState = MonetizationState.initial(debugUnlockAvailable: false);
    when(() => monetizationService.currentState).thenReturn(freeState);
    final hostRepo = _MockHostRepository();
    final keyRepo = _MockKeyRepository();
    final knownHostsRepo = _MockKnownHostsRepository();
    when(() => hostRepo.getById(any())).thenAnswer((_) async => null);
    final fakeSshService = _FakeSshService(
      hostRepository: hostRepo,
      keyRepository: keyRepo,
      knownHostsRepository: knownHostsRepo,
    );
    final fakeAcpManager = FakeAcpSessionManager();

    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        hostRepositoryProvider.overrideWithValue(hostRepo),
        keyRepositoryProvider.overrideWithValue(keyRepo),
        knownHostsRepositoryProvider.overrideWithValue(knownHostsRepo),
        sshServiceProvider.overrideWithValue(fakeSshService),
        monetizationServiceProvider.overrideWithValue(monetizationService),
        acpSessionManagerProvider.overrideWithValue(fakeAcpManager),
        acpSessionManagerStateProvider.overrideWith(
          (ref) => Stream<AcpSessionManagerState>.value(fakeAcpManager.state),
        ),
        allHostsProvider.overrideWith((ref) => Stream.value(const <Host>[])),
        allTerminalThemesProvider.overrideWith(
          (ref) => Future.value(TerminalThemes.all),
        ),
        terminalThemeSettingsProvider.overrideWith(
          _StaticTerminalThemeSettingsNotifier.new,
        ),
        monetizationStateProvider.overrideWith(
          (ref) => Stream.value(freeState),
        ),
      ],
    );
    addTearDown(container.dispose);

    final notifier = container.read(activeSessionsProvider.notifier);
    final first = await notifier.connect(1, forceNew: true);
    final second = await notifier.connect(2, forceNew: true);
    final conn1 = first.connectionId!;
    final conn2 = second.connectionId!;

    // Focus a native ACP session on conn1 so preview updates flow through
    // ActiveSessionsNotifier, and also watch conn1's preview provider.
    notifier.updateSessionNativeAcpFocus(
      conn1,
      key: AcpSessionKey.of(
        hostId: 1,
        providerId: 'builtin:pi',
        bridgeId: 'bridge-1',
        acpSessionId: 'session-1',
      ),
      displayTitle: 'Pi',
    );

    final conn1PreviewArgs = (
      connectionId: conn1,
      lightThemeId: null,
      darkThemeId: null,
      isDark: true,
    );
    final conn2PreviewArgs = (
      connectionId: conn2,
      lightThemeId: null,
      darkThemeId: null,
      isDark: true,
    );

    var waitingRecomputations = 0;
    var attemptRecomputations = 0;
    var idleActiveConnRecomputations = 0;
    var idlePreviewRecomputations = 0;
    var activePreviewRecomputations = 0;

    final subWaiting = container.listen(
      waitingOnYouProvider,
      (_, _) => waitingRecomputations++,
    );
    final subAttempt = container.listen(
      connectionAttemptProvider(1),
      (_, _) => attemptRecomputations++,
    );
    final subIdleConn = container.listen(
      activeConnectionProvider(conn2),
      (_, _) => idleActiveConnRecomputations++,
    );
    final subIdlePreview = container.listen(
      connectionPreviewProvider(conn2PreviewArgs),
      (_, _) => idlePreviewRecomputations++,
    );
    final subActivePreview = container.listen(
      connectionPreviewProvider(conn1PreviewArgs),
      (_, _) => activePreviewRecomputations++,
    );
    addTearDown(() {
      subWaiting.close();
      subAttempt.close();
      subIdleConn.close();
      subIdlePreview.close();
      subActivePreview.close();
    });

    // Let initial preview-viewer microtask settle.
    await pumpEventQueue();
    waitingRecomputations = 0;
    attemptRecomputations = 0;
    idleActiveConnRecomputations = 0;
    idlePreviewRecomputations = 0;
    activePreviewRecomputations = 0;

    // Trigger multiple preview updates on conn1.
    for (var i = 0; i < 5; i++) {
      notifier.updateSessionNativeAcpPreview(conn1, 'Streaming line $i');
      await pumpEventQueue();
    }

    expect(activePreviewRecomputations, 5);
    expect(
      container.read(connectionPreviewProvider(conn1PreviewArgs)).body,
      'Streaming line 4',
    );
    expect(waitingRecomputations, 0);
    expect(attemptRecomputations, 0);
    expect(idleActiveConnRecomputations, 0);
    expect(idlePreviewRecomputations, 0);
  });

  testWidgets(
    'a preview on screen settles, and stays previewed while it changes',
    (tester) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final monetizationService = _MockMonetizationService();
      final freeState = MonetizationState.initial(debugUnlockAvailable: false);
      when(() => monetizationService.currentState).thenReturn(freeState);
      final hostRepo = _MockHostRepository();
      when(() => hostRepo.getById(any())).thenAnswer((_) async => null);
      final keyRepo = _MockKeyRepository();
      final knownHostsRepo = _MockKnownHostsRepository();
      final sshService = _FakeSshService(
        hostRepository: hostRepo,
        keyRepository: keyRepo,
        knownHostsRepository: knownHostsRepo,
      );
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          hostRepositoryProvider.overrideWithValue(hostRepo),
          keyRepositoryProvider.overrideWithValue(keyRepo),
          knownHostsRepositoryProvider.overrideWithValue(knownHostsRepo),
          sshServiceProvider.overrideWithValue(sshService),
          monetizationServiceProvider.overrideWithValue(monetizationService),
          monetizationStateProvider.overrideWith(
            (ref) => Stream.value(freeState),
          ),
          allTerminalThemesProvider.overrideWith(
            (ref) => Future.value(TerminalThemes.all),
          ),
          terminalThemeSettingsProvider.overrideWith(
            _StaticTerminalThemeSettingsNotifier.new,
          ),
        ],
      );
      addTearDown(container.dispose);
      final notifier = container.read(activeSessionsProvider.notifier);
      final connectionId = (await notifier.connect(
        1,
        forceNew: true,
      )).connectionId!;
      final session = sshService.getSession(connectionId)!;
      final seen = <bool>[];
      session.previewed.addListener(() => seen.add(session.previewed.value));

      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: ConnectionPreviewViewer(
            connectionIds: [connectionId],
            child: Consumer(
              builder: (context, ref, _) => Text(
                ref
                    .watch(
                      connectionPreviewProvider((
                        connectionId: connectionId,
                        lightThemeId: null,
                        darkThemeId: null,
                        isDark: true,
                      )),
                    )
                    .body,
                textDirection: TextDirection.ltr,
              ),
            ),
          ),
        ),
      );
      // Each change of `previewed` is a message to the host, and one that led to
      // another would go on every frame.
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(seen, [true]);
      expect(tester.binding.hasScheduledFrame, isFalse);

      notifier.updateSessionNativeAcpFocus(
        connectionId,
        key: AcpSessionKey.of(
          hostId: 1,
          providerId: 'builtin:pi',
          bridgeId: 'bridge-1',
          acpSessionId: 'session-1',
        ),
        displayTitle: 'Pi',
      );
      for (var i = 0; i < 5; i++) {
        notifier.updateSessionNativeAcpPreview(connectionId, 'line $i');
        await tester.pump(const Duration(milliseconds: 16));
      }
      await tester.pump();
      expect(find.text('line 4'), findsOneWidget);
      expect(seen, [true]);

      await tester.pumpWidget(const SizedBox());
      expect(seen, [true, false]);
    },
  );

  test('connectionPreviewProvider does not resurrect cleared nullable fields from cached metadata', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final monetizationService = _MockMonetizationService();
    final freeState = MonetizationState.initial(debugUnlockAvailable: false);
    when(() => monetizationService.currentState).thenReturn(freeState);
    final hostRepo = _MockHostRepository();
    final keyRepo = _MockKeyRepository();
    final knownHostsRepo = _MockKnownHostsRepository();
    when(() => hostRepo.getById(any())).thenAnswer((_) async => null);
    final fakeSshService = _FakeSshService(
      hostRepository: hostRepo,
      keyRepository: keyRepo,
      knownHostsRepository: knownHostsRepo,
    );
    final fakeAcpManager = FakeAcpSessionManager();

    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        hostRepositoryProvider.overrideWithValue(hostRepo),
        keyRepositoryProvider.overrideWithValue(keyRepo),
        knownHostsRepositoryProvider.overrideWithValue(knownHostsRepo),
        sshServiceProvider.overrideWithValue(fakeSshService),
        monetizationServiceProvider.overrideWithValue(monetizationService),
        acpSessionManagerProvider.overrideWithValue(fakeAcpManager),
        acpSessionManagerStateProvider.overrideWith(
          (ref) => Stream<AcpSessionManagerState>.value(fakeAcpManager.state),
        ),
        allHostsProvider.overrideWith((ref) => Stream.value(const <Host>[])),
        allTerminalThemesProvider.overrideWith(
          (ref) => Future.value(TerminalThemes.all),
        ),
        terminalThemeSettingsProvider.overrideWith(
          _StaticTerminalThemeSettingsNotifier.new,
        ),
        monetizationStateProvider.overrideWith(
          (ref) => Stream.value(freeState),
        ),
      ],
    );
    addTearDown(container.dispose);

    final notifier = container.read(activeSessionsProvider.notifier);
    final result = await notifier.connect(1, forceNew: true);
    final connId = result.connectionId!;
    final session = notifier.getSession(connId)!;
    // Populate nullable metadata (windowTitle + OSC 11 background color) and
    // force activeConnectionProvider to cache those non-null values.
    final terminal = session.getOrCreateTerminal()
      ..write('\x1b]2;Build Runner\x07\x1b]11;rgb:22/33/44\x07');
    // Force activeConnectionProvider snapshot refresh while title & OSC color
    // are populated (simulate an unrelated activeSessionsProvider update).
    notifier.updateSessionFontSize(connId, 15);

    final previewArgs = (
      connectionId: connId,
      lightThemeId: null,
      darkThemeId: null,
      isDark: true,
    );
    final subPreview = container.listen(
      connectionPreviewProvider(previewArgs),
      (_, _) {},
    );
    addTearDown(subPreview.close);
    await pumpEventQueue();

    final cachedConn = container.read(activeConnectionProvider(connId));
    expect(cachedConn?.windowTitle, 'Build Runner');
    expect(cachedConn?.terminalColorOverrides?.background, isNotNull);

    final beforeClear = container.read(connectionPreviewProvider(previewArgs));
    expect(beforeClear.title, 'Connection #$connId • Build Runner');
    expect(beforeClear.terminalTheme?.background, const Color(0xFF223344));

    // Now clear windowTitle and OSC color overrides on the live session.
    // This bumps connectionPreviewRevisionProvider without refreshing
    // activeConnectionProvider.
    terminal.write('\x1b]2;\x07\x1b]111\x07');
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await pumpEventQueue();

    // Cached activeConnectionProvider still holds the stale non-null metadata.
    expect(
      container.read(activeConnectionProvider(connId))?.windowTitle,
      'Build Runner',
    );

    // Live connectionPreviewProvider must NOT resurrect the cleared fields.
    final afterClear = container.read(connectionPreviewProvider(previewArgs));
    expect(afterClear.title, 'Connection #$connId');
    expect(
      afterClear.terminalTheme?.background,
      isNot(const Color(0xFF223344)),
    );
  });
}
