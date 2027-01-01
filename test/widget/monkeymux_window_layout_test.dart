// ignore_for_file: public_member_api_docs

import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/host_notifications.dart';
import 'package:monkeyssh/domain/models/monkeymux_acp_bridge.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/models/terminal_backend.dart';
import 'package:monkeyssh/domain/models/terminal_program_status.dart';
import 'package:monkeyssh/domain/models/terminal_progress.dart';
import 'package:monkeyssh/domain/models/terminal_theme.dart';
import 'package:monkeyssh/domain/models/tmux_state.dart';
import 'package:monkeyssh/domain/models/window_linked_artifact.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/agent_launch_preset_service.dart';
import 'package:monkeyssh/domain/services/host_notification_prefs_reader.dart';
import 'package:monkeyssh/domain/services/local_notification_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_window_layout.dart';
import 'package:monkeyssh/domain/services/remote_multiplexer_service.dart';
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/domain/services/ssh_exec_queue.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/domain/services/tmux_service.dart';
import 'package:monkeyssh/presentation/providers/connection_attention_provider.dart';
import 'package:monkeyssh/presentation/screens/terminal_screen.dart';
import 'package:monkeyssh/presentation/shortcuts/app_shortcuts.dart';
import 'package:monkeyssh/presentation/widgets/agent_tool_icon.dart';
import 'package:monkeyssh/presentation/widgets/connection_window_status.dart';
import 'package:monkeyssh/presentation/widgets/mono_header_title.dart';
import 'package:monkeyssh/presentation/widgets/mux_inbox.dart';
import 'package:monkeyssh/presentation/widgets/mux_window_layout_controls.dart';
import 'package:monkeyssh/presentation/widgets/panel_header.dart';
import 'package:monkeyssh/presentation/widgets/tmux_window_navigator.dart';

import '../helpers/mocks.dart';
import '../helpers/tooltip_finder.dart';
import '../support/fake_acp_session_manager.dart';
import 'mux_window_row_cases.dart' show WatchedWindow, countRowBuilds;

Finder _windowsHeader() => find.byWidgetPredicate(
  (widget) => widget is PanelHeader && widget.title == 'windows',
);

class _InboxBridges extends ConnectionBridgeMetadataNotifier {
  @override
  HostBridgeMetadata build() => HostBridgeMetadata.empty;

  void publish({required int turns, int requests = 0}) {
    state = HostBridgeMetadata({
      7: HostBridges(
        connectionId: 42,
        bridges: [
          MonkeyMuxAcpBridgeMetadata(
            id: 'bridge',
            provider: 'Copilot',
            providerId: 'copilot',
            commandHash: 'hash',
            state: MonkeyMuxAcpProviderState.running,
            clientCount: 0,
            pendingRequestCount: requests,
            pendingPermissionCount: requests,
            inFlightTurnCount: turns,
            lastActivity: DateTime(2026),
            startedAt: DateTime(2026),
            nextSequence: 1,
          ),
        ],
      ),
    });
  }
}

class _AlwaysConfirmCloseNotifier extends ConfirmMuxWindowCloseNotifier {
  @override
  bool build() => true;

  @override
  Future<void> setEnabled({required bool enabled}) async {
    state = enabled;
  }
}

class _FakeLayoutMuxService
    implements RemoteMultiplexerService, RemoteMultiplexerWindowLayoutService {
  _FakeLayoutMuxService(
    List<TmuxWindow> initialWindows, {
    bool supportsLayout = true,
  }) : _windows = List<TmuxWindow>.of(initialWindows),
       supportNotifier = ValueNotifier<bool>(supportsLayout);

  List<TmuxWindow> _windows;
  final ValueNotifier<bool> supportNotifier;
  final events = StreamController<TmuxWindowChangeEvent>.broadcast();
  final pinCalls = <({String windowId, bool pinned})>[];
  final moveCalls =
      <({String windowId, bool expectedPinned, String? beforeWindowId})>[];
  Exception? nextError;

  List<TmuxWindow> get windows => List<TmuxWindow>.unmodifiable(_windows);

  void emitWindows(List<TmuxWindow> next) {
    _windows = List<TmuxWindow>.of(next);
    if (!events.isClosed) {
      events.add(TmuxWindowListEvent(_windows));
    }
  }

  @override
  ValueListenable<bool>? windowLayoutSupportListenable(
    SshSession session,
    String sessionName,
  ) => supportNotifier;

  @override
  Future<void> pinWindow(
    SshSession session,
    String sessionName, {
    required String windowId,
    required bool pinned,
  }) async {
    pinCalls.add((windowId: windowId, pinned: pinned));
    final err = nextError;
    if (err != null) {
      nextError = null;
      throw err;
    }
    _windows = projectMonkeyMuxWindowLayout(_windows, [
      MonkeyMuxPinWindowIntent(
        requestId: 'pin-${pinCalls.length}',
        windowId: windowId,
        pinned: pinned,
      ),
    ]);
    events.add(TmuxWindowListEvent(_windows));
  }

  @override
  Future<void> moveWindow(
    SshSession session,
    String sessionName, {
    required String windowId,
    required bool expectedPinned,
    required String? beforeWindowId,
  }) async {
    moveCalls.add((
      windowId: windowId,
      expectedPinned: expectedPinned,
      beforeWindowId: beforeWindowId,
    ));
    final err = nextError;
    if (err != null) {
      nextError = null;
      throw err;
    }
    _windows = projectMonkeyMuxWindowLayout(_windows, [
      MonkeyMuxMoveWindowIntent(
        requestId: 'move-${moveCalls.length}',
        windowId: windowId,
        expectedPinned: expectedPinned,
        beforeWindowId: beforeWindowId,
      ),
    ]);
    events.add(TmuxWindowListEvent(_windows));
  }

  @override
  Future<List<TmuxWindow>> listWindows(
    SshSession session,
    String sessionName, {
    String? extraFlags,
  }) async => List<TmuxWindow>.unmodifiable(_windows);

  @override
  Stream<TmuxWindowChangeEvent> watchWindowChanges(
    SshSession session,
    String sessionName, {
    String? extraFlags,
  }) => events.stream;

  @override
  bool get clientCommandsUseControlChannel => true;

  @override
  Future<void> createWindow(
    SshSession session,
    String sessionName, {
    String? command,
    String? name,
    String? workingDirectory,
    String? extraFlags,
  }) async {}

  @override
  Future<TmuxPaneContext?> currentPaneContext(
    SshSession session,
    String sessionName, {
    SshExecPriority priority = SshExecPriority.normal,
    String? extraFlags,
  }) async => null;

  @override
  Future<String?> currentPanePath(
    SshSession session,
    String sessionName, {
    SshExecPriority priority = SshExecPriority.normal,
    String? extraFlags,
  }) async => null;

  @override
  Future<String?> detectedVersion(
    SshSession session,
    String sessionName, {
    String? extraFlags,
  }) async => '0.1.295';

  @override
  Future<String?> foregroundSessionNameOrThrow(
    SshSession session, {
    String? extraFlags,
  }) async => 'work';

  @override
  Future<bool> hasForegroundClientOrThrow(
    SshSession session,
    String sessionName, {
    String? extraFlags,
  }) async => true;

  @override
  bool isExecChannelCoolingDown(SshSession session) => false;

  @override
  Future<void> killWindow(
    SshSession session,
    String sessionName,
    int windowIndex, {
    String? windowId,
    String? extraFlags,
  }) async {}

  @override
  Future<void> refreshTerminalTheme(
    SshSession session,
    String sessionName,
    TerminalThemeData theme, {
    String? extraFlags,
    bool forceForegroundRedraw = false,
  }) async {}

  @override
  Future<TerminalClientCommandResult> runClientCommand(
    SshSession session,
    String sessionName,
    String command, {
    SshExecPriority priority = SshExecPriority.normal,
  }) async => const TerminalClientCommandResult(output: '', exitCode: 0);

  @override
  Future<void> selectWindow(
    SshSession session,
    String sessionName,
    int windowIndex, {
    String? windowId,
    String? extraFlags,
    Map<int, int>? clientImageSignatures,
    bool suppressReplay = false,
  }) async {}

  void dispose() {
    supportNotifier.dispose();
    unawaited(events.close());
  }
}

TmuxWindow _win(
  String id,
  int index,
  String name, {
  bool active = false,
  bool pinned = false,
}) => TmuxWindow(
  id: id,
  index: index,
  name: name,
  isActive: active,
  isPinned: pinned,
  currentCommand: 'zsh',
);

SshSession _session() => SshSession(
  connectionId: 42,
  hostId: 7,
  client: MockSshClient(),
  config: const SshConnectionConfig(
    hostname: 'example.test',
    port: 22,
    username: 'tester',
  ),
);

Future<void> _pumpNavigatorSheet(
  WidgetTester tester, {
  required RemoteMultiplexerService mux,
  required RemoteMuxBackend backend,
  FakeAcpSessionManager? acpManager,
  _InboxBridges? bridges,
  void Function(TmuxNavigatorAction?)? onResult,
  List<TmuxWindow>? initialWindows,
  bool initialArranging = false,
  bool fromKeyboardShortcut = false,
}) async {
  final session = _session();
  final manager = acpManager ?? FakeAcpSessionManager();
  final database = AppDatabase.forTesting(NativeDatabase.memory());
  addTearDown(database.close);
  final mockTmux = MockTmuxService();
  when(() => mockTmux.prefetchInstalledAgentTools(any()))
      .thenAnswer((_) async {});
  final mockPresets = MockAgentLaunchPresetService();
  when(() => mockPresets.getPresetForHost(any())).thenAnswer((_) async => null);

  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        databaseProvider.overrideWithValue(database),
        tmuxServiceProvider.overrideWithValue(mockTmux),
        agentLaunchPresetServiceProvider.overrideWithValue(mockPresets),
        if (bridges != null)
          connectionBridgeMetadataProvider.overrideWith(() => bridges),
        acpSessionManagerProvider.overrideWithValue(manager),
        acpSessionManagerStateProvider.overrideWith((ref) => manager.states),
        confirmMuxWindowCloseNotifierProvider.overrideWith(
          _AlwaysConfirmCloseNotifier.new,
        ),
      ],
      child: MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => FilledButton(
              onPressed: () async {
                Future<TmuxNavigatorAction?> open() => showTmuxNavigator(
                  context: context,
                  session: session,
                  tmuxSessionName: 'work',
                  remoteMuxBackend: backend,
                  remoteMultiplexerService: mux,
                  isProUser: false,
                  startClisInYoloMode: false,
                  initialWindows: initialWindows,
                  initialArranging: initialArranging,
                );
                final action = await (fromKeyboardShortcut
                    ? runHardwareKeyboardFlow(open)
                    : open());
                onResult?.call(action);
              },
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('Open'));
  await tester.pumpAndSettle();
}

void main() {
  setUpAll(() {
    registerFallbackValue(_session());
  });

  group('Inbox view', () {
    const active = TmuxWindow(
      index: 0,
      id: '@1',
      name: 'Current',
      isActive: true,
      taskStatus: MuxTaskStatus.inProgress,
    );
    const watching = TmuxWindow(
      index: 1,
      id: '@2',
      name: 'Watch CI',
      isActive: false,
      taskStatus: MuxTaskStatus.watching,
    );
    const settled = TmuxWindow(
      index: 2,
      id: '@3',
      name: 'Merged fix',
      isActive: false,
      taskStatus: MuxTaskStatus.settled,
      settledAtEpochSeconds: 200,
    );
    const running = TmuxWindow(
      index: 3,
      id: '@4',
      name: 'Tests',
      isActive: false,
      programStatus: TerminalProgramStatus(
        state: TerminalProgramState.working,
        progress: 40,
      ),
    );
    const blocked = TmuxWindow(
      index: 3,
      id: '@4',
      name: 'Tests',
      isActive: false,
      taskStatus: MuxTaskStatus.inProgress,
      programStatus: TerminalProgramStatus(
        state: TerminalProgramState.blocked,
        kind: TerminalProgramBlockedKind.permission,
      ),
    );
    test('regular view keeps every window on the compact rail', () {
      final regular = MuxInbox<TmuxWindow>(enabled: false);
      for (final window in [active, watching, settled, running, blocked]) {
        expect(
          regular.keep(window, window: window, selected: window.isActive),
          isTrue,
        );
      }
      expect(regular.foldedCount, 0);
    });

    test('a terminal error outranks both a retained bell and settlement', () {
      const failed = TmuxWindow(
        index: 3,
        name: 'Tests',
        isActive: false,
        flags: '!',
        taskStatus: MuxTaskStatus.settled,
        programStatus: TerminalProgramStatus(state: TerminalProgramState.error),
      );
      final inbox = MuxInbox<TmuxWindow>(enabled: true);
      expect(inbox.keep(failed, window: failed, selected: false), isTrue);
      expect(inbox.foldedCount, 0);
    });

    test('a completion alert cannot hide a progress error or warning', () {
      for (final state in [
        TerminalProgressState.error,
        TerminalProgressState.pausedOrWarning,
      ]) {
        for (final bell in [true, false]) {
          final window = TmuxWindow(
            index: 3,
            name: 'Tests',
            isActive: false,
            flags: bell ? '!' : null,
            pendingNotifications: [
              if (!bell) const MuxWindowNotification(seq: 1, payload: 'done'),
            ],
            taskStatus: MuxTaskStatus.settled,
            terminalProgress: TerminalProgress(state: state),
          );
          final inbox = MuxInbox<TmuxWindow>(enabled: true);
          expect(inbox.keep(window, window: window, selected: false), isTrue);
          expect(inbox.foldedCount, 0);
        }
      }
    });

    test('native turns leave Working on a decision, failure or completion', () {
      final session = AcpSessionState(
        key: AcpSessionKey.of(
          hostId: 7,
          providerId: 'copilot',
          bridgeId: 'bridge',
          acpSessionId: 'session',
        ),
        providerLabel: 'Copilot',
        cwd: '/work',
        status: AcpConnectionStatus.ready,
        promptStatus: AcpPromptStatus.streaming,
        createdAt: DateTime(2026),
        lastActivityAt: DateTime(2026),
      );
      bool visible(AcpSessionState state) =>
          MuxInbox<AcpSessionState>(enabled: true)
              .keep(state, session: state, selected: false);
      expect(visible(session), isFalse);
      expect(visible(session.copyWith(pendingAuthentication: true)), isTrue);
      expect(
        visible(session.copyWith(status: AcpConnectionStatus.failed)),
        isTrue,
      );
      expect(
        visible(session.copyWith(promptStatus: AcpPromptStatus.idle)),
        isTrue,
      );
    });

    testWidgets(
      'settled rows keep their window numbers and open newest first',
      (tester) async {
        const earlier = TmuxWindow(
          index: 1,
          id: '@2',
          name: 'Earlier',
          isActive: false,
          flags: '!',
          taskStatus: MuxTaskStatus.settled,
          settledAtEpochSeconds: 100,
        );
        final mux = _FakeLayoutMuxService([active, earlier, settled]);
        addTearDown(mux.dispose);
        TmuxNavigatorAction? result;
        await _pumpNavigatorSheet(
          tester,
          mux: mux,
          backend: RemoteMuxBackend.monkeyMux,
          onResult: (action) => result = action,
        );
        expect(find.text('Settled'), findsNothing);
        expect(
          tester.getTopLeft(find.text('Earlier')).dy,
          lessThan(tester.getTopLeft(find.text('Merged fix')).dy),
        );
        await tester.tap(findTooltip('Inbox view'));
        await tester.pumpAndSettle();
        expect(find.text('Earlier'), findsNothing);
        await tester.tap(find.text('Settled'));
        await tester.pumpAndSettle();
        expect(
          tester.getTopLeft(find.text('Merged fix')).dy,
          lessThan(tester.getTopLeft(find.text('Earlier')).dy),
        );
        await tester.tap(find.text('Merged fix'));
        await tester.pumpAndSettle();
        expect((result! as TmuxSwitchWindowAction).windowId, '@3');
      },
    );
    TmuxWindow native(MuxTaskStatus? report) => TmuxWindow(
      index: 1,
      id: '@2',
      name: 'Build',
      isActive: false,
      nativeAcpBridgeId: 'bridge',
      nativeAcpProviderId: 'copilot',
      nativeAcpSessionId: 'session',
      taskStatus: report,
    );

    AcpSessionState child(String status) => AcpSessionState(
      key: AcpSessionKey.of(
        hostId: 7,
        providerId: 'copilot',
        bridgeId: 'bridge',
        acpSessionId: 'session',
      ),
      providerLabel: 'Copilot',
      title: 'Build',
      cwd: '/work',
      status: AcpConnectionStatus.ready,
      childStates: {
        'child': (
          status: status,
          title: null,
          description: null,
          canCancel: false,
          stopping: false,
        ),
      },
      createdAt: DateTime(2026),
      lastActivityAt: DateTime(2026),
    );

    test(
      'home keeps only a failed session bound to the current conversation',
      () {
        final session = child('running')
            .copyWith(status: AcpConnectionStatus.failed);
        final other = session.copyWith(
          key: AcpSessionKey.of(
            hostId: 7,
            providerId: 'copilot',
            bridgeId: 'bridge',
            acpSessionId: 'old',
          ),
        );
        final entries = buildConnectionWindowEntries(
          windows: [native(MuxTaskStatus.watching)],
          sessions: [session, other],
        );
        expect(entries.single.session, same(session));
        expect(
          buildConnectionWindowEntries(
            windows: [active],
            sessions: [session, other],
          ).single.window,
          same(active),
        );
      },
    );

    testWidgets('compact rail folds running bridges until idle or waiting', (
      tester,
    ) async {
      final mux = _FakeLayoutMuxService([active, native(null)]);
      addTearDown(mux.dispose);
      final bridges = _InboxBridges();
      await _pumpBarHost(
        tester,
        mux: mux,
        placement: TmuxBarPlacement.sidebar,
        initiallyExpanded: false,
        bridges: bridges,
      );
      final container = ProviderScope.containerOf(
        tester.element(find.byType(Scaffold).first),
        listen: false,
      );
      await container
          .read(muxInboxViewProvider.notifier)
          .setEnabled(enabled: true);
      await tester.pumpAndSettle();
      final button = find.byKey(const ValueKey('tmux-sidebar-window-tap-@2'));
      bridges.publish(turns: 1);
      await tester.pumpAndSettle();
      expect(button, findsNothing);
      expect(findTooltip('Show grouped windows'), findsOneWidget);
      bridges.publish(turns: 1, requests: 1);
      await tester.pumpAndSettle();
      expect(button, findsOneWidget);
      bridges.publish(turns: 0);
      await tester.pumpAndSettle();
      expect(button, findsOneWidget);
    });

    testWidgets('expanding a large Working group builds only nearby rows', (
      tester,
    ) async {
      final mux = _FakeLayoutMuxService([
        active,
        for (var i = 1; i <= 120; i++)
          TmuxWindow(
            index: i,
            id: '@$i-ci',
            name: 'Build $i',
            isActive: false,
            taskStatus: MuxTaskStatus.watching,
          ),
      ]);
      addTearDown(mux.dispose);
      await _pumpNavigatorSheet(
        tester,
        mux: mux,
        backend: RemoteMuxBackend.monkeyMux,
      );
      await tester.tap(findTooltip('Inbox view'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Working'));
      await tester.pumpAndSettle();
      expect(find.text('Build 1'), findsOneWidget);
      expect(find.text('Build 120', skipOffstage: false), findsNothing);
      await tester.scrollUntilVisible(
        find.text('Build 120'),
        550,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text('Build 120'), findsOneWidget);
    });

    for (final view in ['sheet', 'sidebar', 'bar']) {
      Future<void> show(
        WidgetTester tester,
        _FakeLayoutMuxService mux, {
        FakeAcpSessionManager? manager,
        _InboxBridges? bridges,
      }) async {
        addTearDown(mux.dispose);
        if (view == 'sheet') {
          await _pumpNavigatorSheet(
            tester,
            mux: mux,
            backend: RemoteMuxBackend.monkeyMux,
            acpManager: manager,
            bridges: bridges,
          );
        } else {
          await _pumpBarHost(
            tester,
            mux: mux,
            placement: view == 'sidebar'
                ? TmuxBarPlacement.sidebar
                : TmuxBarPlacement.bottomOverlay,
            initiallyExpanded: true,
            manager: manager,
            bridges: bridges,
          );
        }
        await tester.tap(findTooltip('Inbox view'));
        await tester.pumpAndSettle();
      }

      testWidgets(
        '$view keeps a bound failure visible and drops dead orphans',
        (tester) async {
          final session = child('running').copyWith(childStates: const {});
          final manager = FakeAcpSessionManager(sessions: [session]);
          final mux = _FakeLayoutMuxService([
            active,
            native(MuxTaskStatus.settled),
          ]);
          await show(tester, mux, manager: manager);
          expect(find.text('Settled'), findsOneWidget);
          for (final status in [
            AcpConnectionStatus.failed,
            AcpConnectionStatus.providerExited,
          ]) {
            manager.emit(
              AcpSessionManagerState(
                sessions: [session.copyWith(status: status)],
              ),
            );
            await tester.pump();
            await tester.pump();
            expect(find.text('Settled'), findsNothing);
            expect(find.text('Build'), findsOneWidget);
          }
          mux.emitWindows([active]);
          await tester.pump();
          await tester.pump();
          expect(find.text('Build'), findsNothing);
        },
      );

      testWidgets(
        '$view surfaces a child action and an error without a new decision card',
        (tester) async {
          final running = child('running');
          final manager = FakeAcpSessionManager();
          await show(
            tester,
            _FakeLayoutMuxService([active, native(MuxTaskStatus.watching)]),
            manager: manager,
          );
          manager.emit(AcpSessionManagerState(sessions: [running]));
          await tester.pump();
          await tester.pump();
          expect(find.text('Working'), findsOneWidget);
          for (final state in [
            child('requires_action'),
            running.copyWith(
              error: const AcpSessionError(
                kind: AcpSessionErrorKind.bridgeUnavailable,
                message: 'Disconnected',
              ),
            ),
          ]) {
            manager.emit(AcpSessionManagerState(sessions: [state]));
            await tester.pump();
            await tester.pump();
            expect(find.text('Working'), findsNothing);
            expect(find.text('Build'), findsOneWidget);
            manager.emit(AcpSessionManagerState(sessions: [running]));
            await tester.pump();
            await tester.pump();
            expect(find.text('Working'), findsOneWidget);
          }
        },
      );

      testWidgets('$view follows detached bridge work, requests and idle', (
        tester,
      ) async {
        final bridges = _InboxBridges();
        final mux = _FakeLayoutMuxService([active, native(null)]);
        await show(tester, mux, bridges: bridges);
        bridges.publish(turns: 1);
        await tester.pump();
        await tester.pump();
        expect(find.text('Working'), findsOneWidget);
        mux.emitWindows([active, native(MuxTaskStatus.inProgress)]);
        await tester.pump();
        await tester.pump();
        bridges.publish(turns: 0);
        await tester.pump();
        await tester.pump();
        expect(find.text('Working'), findsNothing);
        bridges.publish(turns: 1, requests: 1);
        await tester.pump();
        await tester.pump();
        expect(find.text('Working'), findsNothing);
        expect(find.text('permission'), findsOneWidget);
      });

      testWidgets(
        '$view folds settled and returns attention to the main list',
        (tester) async {
          final mux = _FakeLayoutMuxService([
            active,
            watching,
            settled,
            running,
          ]);
          addTearDown(mux.dispose);
          if (view == 'sheet') {
            await _pumpNavigatorSheet(
              tester,
              mux: mux,
              backend: RemoteMuxBackend.monkeyMux,
            );
          } else {
            await _pumpBarHost(
              tester,
              mux: mux,
              placement: view == 'sidebar'
                  ? TmuxBarPlacement.sidebar
                  : TmuxBarPlacement.bottomOverlay,
              initiallyExpanded: true,
            );
          }
          expect(find.text('Merged fix'), findsOneWidget);
          expect(find.text('Watch CI'), findsOneWidget);
          expect(find.text('Working'), findsNothing);
          expect(find.text('Settled'), findsNothing);
          await tester.tap(findTooltip('Inbox view'));
          await tester.pumpAndSettle();
          expect(find.text('Merged fix'), findsNothing);
          await tester.tap(find.text('Settled'));
          await tester.pumpAndSettle();
          expect(find.text('Merged fix'), findsOneWidget);
          await tester.tap(find.text('Settled'));
          await tester.pumpAndSettle();
          expect(find.text('Watch CI'), findsNothing);
          expect(find.text('Tests'), findsNothing);
          expect(find.text('Current'), findsOneWidget);
          expect(
            find.descendant(
              of: find.byKey(const ValueKey('mux-working')),
              matching: find.text('2'),
            ),
            findsOneWidget,
          );
          await tester.tap(find.text('Working'));
          await tester.pumpAndSettle();
          expect(find.text('Watch CI'), findsOneWidget);
          expect(find.text('Tests'), findsOneWidget);
          await tester.tap(find.text('Working'));
          await tester.pumpAndSettle();
          mux.emitWindows([
            active,
            watching,
            _win('@3', 2, 'Resumed'),
            blocked,
          ]);
          await tester.pumpAndSettle();
          expect(find.text('Settled'), findsNothing);
          expect(find.text('Resumed'), findsOneWidget);
          expect(find.text('Tests'), findsOneWidget);
          expect(find.text('Watch CI'), findsNothing);
          expect(
            find.descendant(
              of: find.byKey(const ValueKey('mux-working')),
              matching: find.text('1'),
            ),
            findsOneWidget,
          );
          await tester.tap(findTooltip('Inbox view'));
          await tester.pumpAndSettle();
          expect(find.text('Working'), findsNothing);
          expect(find.text('Watch CI'), findsOneWidget);
          mux.emitWindows([active, watching, settled]);
          await tester.pumpAndSettle();
          expect(find.text('Merged fix'), findsOneWidget);
          expect(find.text('Settled'), findsNothing);
        },
      );
    }
  });

  group('Arrange keeps the window list stationary', () {
    for (final view in ['bar', 'sidebar', 'sheet']) {
      for (final viewPosition in ['short', 'scrolled', 'bottom']) {
        testWidgets('$view $viewPosition rows retain their positions', (
          tester,
        ) async {
          if (viewPosition == 'bottom') {
            tester.platformDispatcher.textScaleFactorTestValue = 1.3;
            addTearDown(
              tester.platformDispatcher.clearTextScaleFactorTestValue,
            );
          }
          final count = viewPosition == 'short' ? 2 : 16;
          final windows = [
            for (var i = 0; i < count; i++)
              _win(
                '@$i',
                i,
                i == 1 || i == 6
                    ? 'A long window title that wraps onto a second line $i'
                    : 'Window $i',
                active: i == 0,
                pinned: i == 0,
              ),
          ];
          final mux = _FakeLayoutMuxService(windows);
          addTearDown(mux.dispose);
          final sheet = view == 'sheet';
          if (sheet) {
            await _pumpNavigatorSheet(
              tester,
              mux: mux,
              backend: RemoteMuxBackend.monkeyMux,
              initialWindows: windows,
            );
          } else {
            await _pumpBarHost(
              tester,
              mux: mux,
              placement: view == 'sidebar'
                  ? TmuxBarPlacement.sidebar
                  : TmuxBarPlacement.bottomOverlay,
              initiallyExpanded: true,
            );
          }
          final toggle = find.byKey(
            ValueKey(
              sheet ? 'mux-navigator-arrange-button' : 'mux-bar-arrange-button',
            ),
          );
          Finder tile(int i) =>
              find.byKey(ValueKey('${sheet ? 'tmux' : 'monkeymux'}-window-$i'));
          Finder title(int i) => find.descendant(
            of: tile(i),
            matching: find.text(windows[i].listTitle),
          );
          ScrollPosition pos(int i) =>
              Scrollable.of(tester.element(tile(i))).position;
          if (viewPosition != 'short') {
            final start = pos(0);
            start.jumpTo(
              viewPosition == 'bottom' ? start.maxScrollExtent : 284,
            );
            await tester.pumpAndSettle();
          }
          final a = switch (viewPosition) {
            'bottom' => count - 2,
            'scrolled' => 5,
            _ => 0,
          };
          final b = a + 1;
          final offset = pos(a).pixels;
          final bounds = {
            for (final i in [a, b])
              i: (tester.getRect(tile(i)), tester.getRect(title(i))),
          };
          for (final arranging in [true, false]) {
            await tester.tap(toggle);
            await tester.pumpAndSettle();
            expect(pos(a).pixels, closeTo(offset, .1));
            for (final i in [a, b]) {
              expect(
                tester.getRect(tile(i)),
                bounds[i]!.$1,
                reason: 'Window $i moved when arranging=$arranging',
              );
              expect(
                tester.getRect(title(i)),
                bounds[i]!.$2,
                reason: 'Title $i shifted when arranging=$arranging',
              );
              expect(
                find.descendant(
                  of: tile(i),
                  matching: findTooltip(RegExp('^Close window “')),
                ),
                arranging ? findsNothing : findsOneWidget,
              );
            }
            expect(tester.takeException(), isNull);
          }
        });
      }
    }
  });

  group('Navigator sheet pin & reorder', () {
    testWidgets('large type keeps all switcher actions below the heading', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(const Size(320, 670));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final mux = _FakeLayoutMuxService([
        _win('@1', 0, 'shell', active: true),
        _win('@2', 1, 'agent'),
      ]);
      addTearDown(mux.dispose);
      await _pumpNavigatorSheet(
        tester,
        mux: mux,
        backend: RemoteMuxBackend.monkeyMux,
        initialWindows: mux.windows,
      );
      final heading = find.descendant(
        of: _windowsHeader(),
        matching: find.byType(MonoHeaderTitle),
      );
      expect(heading, findsOneWidget);
      for (final action in [
        find.byKey(const ValueKey('mux-shortcuts-toggle')),
        find.byKey(const ValueKey('mux-navigator-arrange-button')),
        find.descendant(
          of: _windowsHeader(),
          matching: find.widgetWithIcon(IconButton, Icons.close),
        ),
      ]) {
        expect(action.hitTestable(), findsOneWidget);
        expect(
          tester.getTopLeft(action).dy,
          greaterThanOrEqualTo(tester.getBottomLeft(heading).dy),
        );
        expect(
          tester.getSize(action).shortestSide,
          greaterThanOrEqualTo(48),
          reason: action.toString(),
        );
      }
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'hides arrange and pin controls for older servers without window-layout-v1',
      (tester) async {
        final mux = _FakeLayoutMuxService([
          _win('@1', 0, 'shell', active: true),
          _win('@2', 1, 'logs'),
        ], supportsLayout: false);
        addTearDown(mux.dispose);

        await _pumpNavigatorSheet(
          tester,
          mux: mux,
          backend: RemoteMuxBackend.monkeyMux,
        );

        expect(
          find.byKey(const ValueKey('mux-navigator-arrange-button')),
          findsNothing,
        );
        expect(find.byIcon(Icons.push_pin), findsNothing);
        // Long press does not open a layout menu on unsupported servers.
        await tester.longPress(find.text('logs'));
        await tester.pumpAndSettle();
        expect(find.text('Pin to top'), findsNothing);
      },
    );

    testWidgets(
      'shows muted pin indicator, partition divider, context menu without Move up/down, and enters Arrange from right-click',
      (tester) async {
        final mux = _FakeLayoutMuxService([
          _win('@1', 0, 'shell', active: true),
          _win('@2', 1, 'logs'),
          _win('@3', 2, 'tests'),
        ]);
        addTearDown(mux.dispose);

        TmuxNavigatorAction? action;
        await _pumpNavigatorSheet(
          tester,
          mux: mux,
          backend: RemoteMuxBackend.monkeyMux,
          onResult: (value) => action = value,
        );

        // At rest with no pinned windows: zero pin icons, no partition divider.
        expect(find.byIcon(Icons.push_pin), findsNothing);
        expect(
          find.byKey(const ValueKey('mux-pinned-partition-divider')),
          findsNothing,
        );

        // Long-press "tests" -> Pin to top; sheet stays open.
        await tester.longPress(find.text('tests'));
        await tester.pumpAndSettle();
        expect(find.text('Pin to top'), findsOneWidget);
        expect(find.text('Arrange windows'), findsOneWidget);
        expect(find.text('Move up'), findsNothing);
        expect(find.text('Move down'), findsNothing);
        await tester.tap(find.text('Pin to top'));
        await tester.pumpAndSettle();

        expect(mux.pinCalls, [(windowId: '@3', pinned: true)]);
        expect(action, isNull);
        expect(_windowsHeader(), findsOneWidget);
        expect(
          find.byKey(const ValueKey('tmux-window-pin-indicator-@3')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('mux-pinned-partition-divider')),
          findsOneWidget,
        );

        // Right-click "logs" -> Arrange windows enters Arrange mode directly.
        final logsCenter = tester.getCenter(find.text('logs'));
        final gesture = await tester.startGesture(
          logsCenter,
          kind: PointerDeviceKind.mouse,
          buttons: kSecondaryMouseButton,
        );
        await gesture.up();
        await tester.pumpAndSettle();
        expect(find.text('Move up'), findsNothing);
        expect(find.text('Move down'), findsNothing);
        await tester.tap(find.text('Arrange windows'));
        await tester.pumpAndSettle();

        expect(find.text('Done'), findsOneWidget);
        // Sheet still open.
        expect(_windowsHeader(), findsOneWidget);
      },
    );

    testWidgets(
      'Arrange mode reorders via drag handles, disables row tap, protects orphans, and Escape exits Arrange before closing sheet',
      (tester) async {
        final acpManager = FakeAcpSessionManager(
          sessions: [
            AcpSessionState(
              key: AcpSessionKey.of(
                hostId: 7,
                providerId: 'copilot',
                bridgeId: 'orphan-bridge',
                acpSessionId: 'sess-1',
              ),
              providerLabel: 'Copilot',
              cwd: '/work',
              status: AcpConnectionStatus.ready,
              createdAt: DateTime(2026),
              lastActivityAt: DateTime(2026),
            ),
          ],
        );
        final mux = _FakeLayoutMuxService([
          _win('@1', 0, 'pinned-one', pinned: true),
          _win('@2', 1, 'alpha', active: true),
          _win('@3', 2, 'beta'),
          _win('@4', 3, 'gamma'),
        ]);
        addTearDown(mux.dispose);

        final previousStrategy = FocusManager.instance.highlightStrategy;
        FocusManager.instance.highlightStrategy =
            FocusHighlightStrategy.alwaysTraditional;
        addTearDown(() {
          FocusManager.instance.highlightStrategy = previousStrategy;
        });

        TmuxNavigatorAction? action;
        await _pumpNavigatorSheet(
          tester,
          mux: mux,
          backend: RemoteMuxBackend.monkeyMux,
          acpManager: acpManager,
          initialWindows: mux.windows,
          fromKeyboardShortcut: true,
          onResult: (value) => action = value,
        );

        // Enter Arrange mode via header button.
        await tester.tap(
          find.byKey(const ValueKey('mux-navigator-arrange-button')),
        );
        await tester.pumpAndSettle();

        expect(find.text('Done'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('mux-pinned-partition-divider')),
          findsOneWidget,
        );
        expect(findTooltip('Unpin'), findsOneWidget);
        expect(findTooltip('Pin to top'), findsNWidgets(3));
        // Close buttons replaced while arranging.
        expect(findTooltip(RegExp('^Close window “')), findsNothing);
        // Single-window pinned partition can still pin/unpin, has no drag listener.
        expect(
          find.byKey(const ValueKey('mux-arrange-pin-@1')),
          findsOneWidget,
        );
        expect(
          find.ancestor(
            of: find.byKey(const ValueKey('mux-arrange-drag-@1')),
            matching: find.byType(ReorderableDragStartListener),
          ),
          findsNothing,
        );
        // Orphan native session has neither pin nor drag controls.
        expect(
          find.byKey(const ValueKey('mux-arrange-pin-orphan-bridge')),
          findsNothing,
        );

        // Tapping a row body in Arrange does NOT switch/close the sheet.
        await tester.tap(find.text('beta'));
        await tester.pumpAndSettle();
        expect(action, isNull);
        expect(find.text('Done'), findsOneWidget);

        // Drag "gamma" handle upward smoothly past "alpha"'s top edge.
        final gammaCenter = tester.getCenter(
          find.byKey(const ValueKey('mux-arrange-drag-@4')),
        );
        final alphaTop = tester.getTopLeft(
          find.byKey(const ValueKey('mux-arrange-drag-@2')),
        );
        final totalDy = alphaTop.dy - 10 - gammaCenter.dy;
        final dragGesture = await tester.startGesture(gammaCenter);
        await tester.pump();
        const steps = 10;
        for (var step = 0; step < steps; step += 1) {
          await dragGesture.moveBy(Offset(0, totalDy / steps));
          await tester.pump(const Duration(milliseconds: 20));
        }
        await dragGesture.up();
        await tester.pumpAndSettle();

        expect(mux.moveCalls, hasLength(1));
        expect(mux.moveCalls.single.windowId, '@4');
        expect(mux.moveCalls.single.expectedPinned, isFalse);
        expect(mux.moveCalls.single.beforeWindowId, '@2');
        expect(mux.windows.map((w) => w.id), ['@1', '@4', '@2', '@3']);

        // First Escape leaves Arrange mode without closing the sheet.
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(find.text('Arrange'), findsOneWidget);
        expect(_windowsHeader(), findsOneWidget);

        // Second Escape closes the sheet.
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(_windowsHeader(), findsNothing);
      },
    );

    testWidgets(
      'surfaces inline layout error and uses pinned-window close confirmation copy',
      (tester) async {
        final mux = _FakeLayoutMuxService([
          _win('@1', 0, 'deploy', active: true, pinned: true),
          _win('@2', 1, 'logs'),
        ]);
        addTearDown(mux.dispose);

        await _pumpNavigatorSheet(
          tester,
          mux: mux,
          backend: RemoteMuxBackend.monkeyMux,
        );

        // Error from layout service renders inline without dismissing sheet.
        mux.nextError = const MonkeyMuxWindowLayoutException(
          'Destination window closed.',
        );
        await tester.tap(
          find.byKey(const ValueKey('mux-navigator-arrange-button')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('mux-arrange-pin-@1')));
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('mux-layout-error-banner')),
          findsOneWidget,
        );
        expect(find.text('Destination window closed.'), findsOneWidget);

        // Leave Arrange and tap close on pinned window -> pinned confirmation copy.
        await tester.tap(
          find.byKey(const ValueKey('mux-navigator-arrange-button')),
        );
        await tester.pumpAndSettle();
        await tester.tap(findTooltip(RegExp('^Close window “')).first);
        await tester.pumpAndSettle();
        expect(find.text('Close pinned window?'), findsOneWidget);
      },
    );

    testWidgets(
      'Alt+ArrowUp moves focused window earlier and exposes custom semantics actions',
      (tester) async {
        final semantics = tester.ensureSemantics();

        final previousStrategy = FocusManager.instance.highlightStrategy;
        FocusManager.instance.highlightStrategy =
            FocusHighlightStrategy.alwaysTraditional;
        addTearDown(() {
          FocusManager.instance.highlightStrategy = previousStrategy;
        });

        final mux = _FakeLayoutMuxService([
          _win('@1', 0, 'alpha', active: true),
          _win('@2', 1, 'beta'),
        ]);
        addTearDown(mux.dispose);

        await _pumpNavigatorSheet(
          tester,
          mux: mux,
          backend: RemoteMuxBackend.monkeyMux,
          initialWindows: mux.windows,
          initialArranging: true,
          fromKeyboardShortcut: true,
        );

        expect(
          find.bySemanticsLabel(RegExp('beta, unpinned, position 2 of 2')),
          findsOneWidget,
        );

        // First row ("alpha", active) starts focused; ArrowDown moves to "beta",
        // then Alt+ArrowUp moves "beta" before "alpha".
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump();
        await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
        await tester.pumpAndSettle();

        expect(mux.moveCalls, [
          (windowId: '@2', expectedPinned: false, beforeWindowId: '@1'),
        ]);
        expect(mux.windows.map((w) => w.id), ['@2', '@1']);
        semantics.dispose();
      },
    );

    testWidgets(
      'single-window workspace hides Arrange, 1+1 uses non-drag hint, and closing to 1 window exits Arrange',
      (tester) async {
        final mux = _FakeLayoutMuxService([
          _win('@1', 0, 'solo', active: true),
        ]);
        addTearDown(mux.dispose);

        await _pumpNavigatorSheet(
          tester,
          mux: mux,
          backend: RemoteMuxBackend.monkeyMux,
        );

        expect(
          find.byKey(const ValueKey('mux-navigator-arrange-button')),
          findsNothing,
        );
        // Long-press still allows Pin/Unpin, without offering Arrange windows.
        await tester.longPress(find.text('solo'));
        await tester.pumpAndSettle();
        expect(find.text('Pin to top'), findsOneWidget);
        expect(find.text('Arrange windows'), findsNothing);
        await tester.tapAt(Offset.zero);
        await tester.pumpAndSettle();

        // Add a second window in the other partition (1 pinned + 1 unpinned):
        // Arrange appears and uses the non-drag hint copy.
        mux.emitWindows([
          _win('@1', 0, 'solo', active: true, pinned: true),
          _win('@2', 1, 'logs'),
        ]);
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const ValueKey('mux-navigator-arrange-button')),
        );
        await tester.pumpAndSettle();
        expect(find.text('Done'), findsOneWidget);
        expect(
          find.text('Tap a pin to move windows between pinned and other.'),
          findsOneWidget,
        );

        // When @2 closes, Arrange mode exits automatically.
        mux.emitWindows([_win('@1', 0, 'solo', active: true, pinned: true)]);
        await tester.pumpAndSettle();
        expect(find.text('Done'), findsNothing);
        expect(
          find.byKey(const ValueKey('mux-navigator-arrange-button')),
          findsNothing,
        );
      },
    );

    testWidgets(
      'context menu items meet minimum mobile touch targets and Home mode omits Arrange',
      (tester) async {
        final mux = _FakeLayoutMuxService([
          _win('@1', 0, 'shell', active: true),
          _win('@2', 1, 'logs'),
        ]);
        addTearDown(mux.dispose);

        await _pumpNavigatorSheet(
          tester,
          mux: mux,
          backend: RemoteMuxBackend.monkeyMux,
        );

        await tester.longPress(find.text('logs'));
        await tester.pumpAndSettle();

        expect(find.text('Move up'), findsNothing);
        expect(find.text('Move down'), findsNothing);

        for (final key in const [
          ValueKey('mux-window-menu-pin'),
          ValueKey('mux-window-menu-arrange'),
          ValueKey('mux-window-menu-close'),
        ]) {
          final size = tester.getSize(find.byKey(key));
          expect(
            size.height,
            greaterThanOrEqualTo(kMinInteractiveDimension),
            reason: 'menu item $key must meet Android 48dp touch target',
          );
        }

        // Connections uses the same pinned section, without an Arrange action.
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (context) => FilledButton(
                  onPressed: () {
                    unawaited(
                      showMuxWindowContextMenu(
                        context: context,
                        isPinned: false,
                        showArrange: false,
                      ),
                    );
                  },
                  child: const Text('HomeMenu'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('HomeMenu'));
        await tester.pumpAndSettle();

        expect(find.text('Pin to top'), findsOneWidget);
        expect(find.text('Move up'), findsNothing);
        expect(find.text('Move down'), findsNothing);
        expect(find.text('Arrange windows'), findsNothing);
        expect(find.text('Close window'), findsOneWidget);
      },
    );

    testWidgets(
      'restores keyboard focus after moving a row across partitions without relying on FocusNode.debugLabel',
      (tester) async {
        final previousStrategy = FocusManager.instance.highlightStrategy;
        FocusManager.instance.highlightStrategy =
            FocusHighlightStrategy.alwaysTraditional;
        addTearDown(() {
          FocusManager.instance.highlightStrategy = previousStrategy;
        });

        final mux = _FakeLayoutMuxService([
          _win('@1', 0, 'alpha', active: true),
          _win('@2', 1, 'beta'),
        ]);
        addTearDown(mux.dispose);

        await _pumpNavigatorSheet(
          tester,
          mux: mux,
          backend: RemoteMuxBackend.monkeyMux,
          initialWindows: mux.windows,
          initialArranging: true,
          fromKeyboardShortcut: true,
        );

        // Focus moves from "alpha" to "beta", then pinning moves "beta" into
        // the pinned sliver (creating a brand-new MuxWindowRow + FocusNode).
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('mux-arrange-pin-@2')));
        await tester.pumpAndSettle();

        final primary = FocusManager.instance.primaryFocus;
        expect(primary, isNotNull);
        expect(primary!.debugLabel, isNull);
        expect(isMuxWindowRowFocusNode(primary, '@2'), isTrue);
      },
    );

    testWidgets(
      'preserves row element and keyboard focus across remote reorders in both pinned and unpinned partitions',
      (tester) async {
        final previousStrategy = FocusManager.instance.highlightStrategy;
        FocusManager.instance.highlightStrategy =
            FocusHighlightStrategy.alwaysTraditional;
        addTearDown(() {
          FocusManager.instance.highlightStrategy = previousStrategy;
        });

        final mux = _FakeLayoutMuxService([
          _win('@1', 0, 'pin-a', active: true, pinned: true),
          _win('@2', 1, 'pin-b', pinned: true),
          _win('@3', 2, 'work-a'),
          _win('@4', 3, 'work-b'),
        ]);
        addTearDown(mux.dispose);

        await _pumpNavigatorSheet(
          tester,
          mux: mux,
          backend: RemoteMuxBackend.monkeyMux,
          initialWindows: mux.windows,
          fromKeyboardShortcut: true,
        );

        // Move focus to pinned row @2 ("pin-b").
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump();
        final pinnedFocusBefore = FocusManager.instance.primaryFocus;
        expect(pinnedFocusBefore, isNotNull);
        expect(isMuxWindowRowFocusNode(pinnedFocusBefore!, '@2'), isTrue);

        // Remote client reorders the pinned partition: @2 moves to index 0.
        mux.emitWindows([
          _win('@2', 0, 'pin-b', pinned: true),
          _win('@1', 1, 'pin-a', active: true, pinned: true),
          _win('@3', 2, 'work-a'),
          _win('@4', 3, 'work-b'),
        ]);
        await tester.pump();

        expect(
          identical(FocusManager.instance.primaryFocus, pinnedFocusBefore),
          isTrue,
        );

        // Move focus into the unpinned partition to @4 ("work-b").
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump();
        final unpinnedFocusBefore = FocusManager.instance.primaryFocus;
        expect(unpinnedFocusBefore, isNotNull);
        expect(isMuxWindowRowFocusNode(unpinnedFocusBefore!, '@4'), isTrue);

        // Remote client reorders the unpinned partition: @4 moves before @3.
        mux.emitWindows([
          _win('@2', 0, 'pin-b', pinned: true),
          _win('@1', 1, 'pin-a', active: true, pinned: true),
          _win('@4', 2, 'work-b'),
          _win('@3', 3, 'work-a'),
        ]);
        await tester.pump();

        expect(
          identical(FocusManager.instance.primaryFocus, unpinnedFocusBefore),
          isTrue,
        );

        // Remote client unpins all pinned rows (removing the pinned sliver):
        // keyed unpinned SliverList preserves @4's FocusNode.
        mux.emitWindows([
          _win('@4', 0, 'work-b'),
          _win('@2', 1, 'pin-b'),
          _win('@1', 2, 'pin-a', active: true),
          _win('@3', 3, 'work-a'),
        ]);
        await tester.pump();

        expect(
          identical(FocusManager.instance.primaryFocus, unpinnedFocusBefore),
          isTrue,
        );
      },
    );

    testWidgets(
      'cancels an in-flight drag cleanly if another client reorders the partition before drop',
      (tester) async {
        final mux = _FakeLayoutMuxService([
          _win('@1', 0, 'alpha', active: true),
          _win('@2', 1, 'beta'),
          _win('@3', 2, 'gamma'),
        ]);
        addTearDown(mux.dispose);

        await _pumpNavigatorSheet(
          tester,
          mux: mux,
          backend: RemoteMuxBackend.monkeyMux,
          initialWindows: mux.windows,
          initialArranging: true,
        );

        final betaCenter = tester.getCenter(
          find.byKey(const ValueKey('mux-arrange-drag-@2')),
        );
        final alphaTop = tester.getTopLeft(
          find.byKey(const ValueKey('mux-arrange-drag-@1')),
        );
        final totalDy = alphaTop.dy - 10 - betaCenter.dy;
        final dragGesture = await tester.startGesture(betaCenter);
        await tester.pump();
        const steps = 10;
        for (var step = 0; step < steps; step += 1) {
          await dragGesture.moveBy(Offset(0, totalDy / steps));
          await tester.pump(const Duration(milliseconds: 20));
        }

        // Remote device swaps alpha and beta while drag is in flight.
        mux.emitWindows([
          _win('@2', 0, 'beta'),
          _win('@1', 1, 'alpha', active: true),
          _win('@3', 2, 'gamma'),
        ]);
        await tester.pump();

        await dragGesture.up();
        await tester.pumpAndSettle();

        expect(mux.moveCalls, isEmpty);
        expect(
          find.text('Window order changed on another device.'),
          findsOneWidget,
        );
      },
    );
  });

  for (final (name, placement, expanded) in [
    ('sidebar', TmuxBarPlacement.sidebar, true),
    ('phone bar', TmuxBarPlacement.bottomOverlay, true),
    ('rail', TmuxBarPlacement.sidebar, false),
  ]) {
    group('$name window rows', () {
      late _FakeLayoutMuxService mux;
      late _BarHostResult host;
      Finder title(String text) =>
          expanded ? find.text(text) : findTooltip('Switch to $text');

      Future<void> pump(WidgetTester tester, List<TmuxWindow> windows) async {
        mux = _FakeLayoutMuxService(windows);
        addTearDown(mux.dispose);
        host = await _pumpBarHost(
          tester,
          mux: mux,
          placement: placement,
          initiallyExpanded: expanded,
        );
      }

      testWidgets('a new title builds only its own row', (tester) async {
        var titles = 0;
        final windows = [
          _win('@0', 0, 'window 0', active: true),
          for (var i = 1; i < 30; i++)
            WatchedWindow(_win('@$i', i, 'window $i'), () => titles++),
        ];
        await pump(tester, windows);
        expect(find.byType(AgentToolIcon), findsAtLeastNWidgets(30));
        expect(titles, isPositive);
        titles = 0;

        final built = await countRowBuilds<AgentToolIcon>(() async {
          mux.events.add(TmuxWindowSnapshotEvent(_win('@4', 4, 'compile')));
          await tester.pumpAndSettle();
        });
        expect(built, 1);
        expect(title('compile'), findsOneWidget);
        expect(titles, 0, reason: 'other titles are not worked out again');
      });

      testWidgets('linked artifacts build only a row they are new to', (
        tester,
      ) async {
        // Every snapshot comes with new windows and new lists of artifacts.
        List<TmuxWindow> snapshot({
          required int linked,
          String last = 'last',
        }) => [
          _win('@0', 0, 'first', active: true),
          for (var i = 1; i < 8; i++)
            _win('@$i', i, 'window $i').copyWith(
              linkedArtifacts: [
                if (i <= linked)
                  WindowLinkedArtifact(
                    kind: LinkedArtifactKind.pullRequest,
                    url: 'https://example.com/app/pull/$i',
                    number: i,
                  ),
              ],
            ),
          _win('@8', 8, last),
        ];

        Future<int> rebuilds(List<TmuxWindow> windows) =>
            countRowBuilds<AgentToolIcon>(() async {
              mux.emitWindows(windows);
              await tester.pumpAndSettle();
            });

        await pump(tester, snapshot(linked: 3));
        // A narrow sidebar has no room for the icon, and the rail offers no
        // artifacts at all.
        final offers = find.byWidgetPredicate(
          (widget) =>
              widget is Semantics &&
              (widget.properties.customSemanticsActions?.keys ?? const []).any(
                (action) => action.label == 'Linked artifacts (1)',
              ),
        );
        expect(offers, findsNWidgets(expanded ? 3 : 0));
        expect(await rebuilds(snapshot(linked: 3)), 0);
        expect(await rebuilds(snapshot(linked: 3, last: 'renamed')), 1);
        expect(await rebuilds(snapshot(linked: 4, last: 'renamed')), 1);
        expect(offers, findsNWidgets(expanded ? 4 : 0));
      });

      testWidgets('rows follow windows that close, move, open and rename', (
        tester,
      ) async {
        await pump(tester, [
          _win('@1', 0, 'one', active: true),
          _win('@2', 1, 'two'),
          _win('@3', 2, 'three'),
          _win('@4', 3, 'four'),
        ]);
        // @2 closes, so the others are renumbered; @4 moves above @3 and is
        // renamed, and @5 opens.
        mux.emitWindows([
          _win('@1', 0, 'one', active: true),
          _win('@4', 1, 'fourth'),
          _win('@3', 2, 'three'),
          _win('@5', 3, 'five'),
        ]);
        await tester.pumpAndSettle();

        expect(title('two'), findsNothing);
        expect(title('four'), findsNothing);
        final tops = [
          for (final name in ['one', 'fourth', 'three', 'five'])
            tester.getTopLeft(title(name)).dy,
        ];
        expect(tops, [...tops]..sort());

        await tester.tap(title('fourth'));
        await tester.pump();
        final action = host.actions.single as TmuxSwitchWindowAction;
        expect((action.windowIndex, action.windowId), (1, '@4'));
        await tester.pumpAndSettle();
      });
    });
  }

  group('Expandable bar & sidebar layout affordances', () {
    testWidgets(
      'RTL rail keeps selection, progress and window number separate',
      (tester) async {
        final mux = _FakeLayoutMuxService([
          const TmuxWindow(
            index: 3,
            id: '@4',
            name: 'build',
            isActive: true,
            terminalProgress: TerminalProgress(
              state: TerminalProgressState.normal,
              percentage: 50,
            ),
          ),
        ]);
        addTearDown(mux.dispose);
        await _pumpBarHost(
          tester,
          mux: mux,
          placement: TmuxBarPlacement.sidebar,
          initiallyExpanded: false,
          direction: TextDirection.rtl,
          theme: FluttyTheme.dark.copyWith(
            platform: defaultTargetPlatform,
            colorScheme: FluttyTheme.dark.colorScheme.copyWith(
              primaryContainer: const Color(0xff253735),
              onPrimaryContainer: const Color(0xff334844),
            ),
          ),
        );
        final check = tester.getRect(
          find.byKey(const ValueKey('mux-rail-selected')),
        );
        final number = tester.getRect(
          find.byKey(const ValueKey('tmux-sidebar-window-index-3')),
        );
        final progress = tester.getRect(
          find.byKey(const ValueKey('monkeymux-sidebar-progress-3')),
        );
        expect(check.overlaps(number), isFalse);
        expect(check.overlaps(progress), isFalse);
        final tile = find.byKey(const ValueKey('tmux-sidebar-window-3'));
        final ink = tester.widget<Ink>(
          find.descendant(of: tile, matching: find.byType(Ink)).first,
        );
        final fill = (ink.decoration! as BoxDecoration).color!;
        final mark = tester.widget<Icon>(
          find.byKey(const ValueKey('mux-rail-selected')),
        );
        final icon = tester.widget<AgentToolIcon>(
          find.descendant(of: tile, matching: find.byType(AgentToolIcon)),
        );
        for (final color in [mark.color!, icon.color!]) {
          expect(contrastRatio(color, fill), greaterThanOrEqualTo(4.5));
        }
        expect(tester.getSemantics(tile), isSemantics(isSelected: true));
        final minimum = defaultTargetPlatform == TargetPlatform.iOS
            ? 44.0
            : 48.0;
        expect(
          tester.getSize(tile).shortestSide,
          greaterThanOrEqualTo(minimum),
        );
        final add = find.byKey(const ValueKey('tmux-sidebar-new-window'));
        expect(tester.getSize(add).shortestSide, greaterThanOrEqualTo(minimum));
      },
      variant: const TargetPlatformVariant(<TargetPlatform>{
        TargetPlatform.android,
        TargetPlatform.iOS,
      }),
    );

    testWidgets(
      'collapsed sidebar rail shows pinned divider + indicator without drag; expanded Arrange blocks diagonal sidebar collapse',
      (tester) async {
        final mux = _FakeLayoutMuxService([
          _win('@1', 0, 'prod', pinned: true),
          _win('@2', 1, 'dev', active: true),
          _win('@3', 2, 'logs'),
        ]);
        addTearDown(mux.dispose);

        final fixture = await _pumpBarHost(
          tester,
          mux: mux,
          placement: TmuxBarPlacement.sidebar,
          initiallyExpanded: false,
        );

        // Collapsed rail shows divider between pinned and unpinned + pin glyph.
        expect(
          find.byKey(const ValueKey('mux-sidebar-rail-pinned-divider')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('monkeymux-sidebar-pinned-@1')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('mux-bar-arrange-button')),
          findsNothing,
        );
        expect(findTooltip('Switch to prod (pinned)'), findsOneWidget);

        // Expand sidebar and enter Arrange mode.
        await tester.tap(find.byKey(const ValueKey('tmux-handle-bar')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('mux-bar-arrange-button')));
        await tester.pumpAndSettle();
        expect(find.text('Done'), findsOneWidget);

        // Diagonal drag starting on a row must NOT trigger sidebar drag/collapse.
        final rowCenter = tester.getCenter(find.text('dev'));
        await tester.dragFrom(rowCenter, const Offset(-90, -25));
        await tester.pumpAndSettle();
        expect(fixture.sidebarDragOffsets.where((o) => o != 0), isEmpty);
        expect(find.text('Done'), findsOneWidget);
      },
    );

    testWidgets(
      'cramped bottom bar opens modal navigator sheet directly in Arrange mode',
      (tester) async {
        final mux = _FakeLayoutMuxService([
          _win('@1', 0, 'alpha', active: true),
          _win('@2', 1, 'beta'),
        ]);
        addTearDown(mux.dispose);

        await _pumpBarHost(
          tester,
          mux: mux,
          placement: TmuxBarPlacement.bottomOverlay,
          initiallyExpanded: true,
          availableHeight: 160,
        );

        await tester.tap(find.byKey(const ValueKey('mux-bar-arrange-button')));
        await tester.pumpAndSettle();

        // Opened modal sheet directly in Arrange mode ("windows" + "Done").
        expect(_windowsHeader(), findsOneWidget);
        expect(find.text('Done'), findsOneWidget);
      },
    );

    testWidgets(
      'regression: optimistic select followed by reorder before ACK closes the selected window ID, not its former neighbor',
      (tester) async {
        final mux = _FakeLayoutMuxService([
          _win('@1', 0, 'shell', active: true),
          _win('@2', 1, 'agent'),
        ]);
        addTearDown(mux.dispose);

        final fixture = await _pumpBarHost(
          tester,
          mux: mux,
          placement: TmuxBarPlacement.sidebar,
          initiallyExpanded: true,
        );

        // Optimistically select @2 (currently at index 1) without server ACK.
        await tester.tap(find.text('agent'));
        await tester.pump();
        expect(fixture.actions.last, isA<TmuxSwitchWindowAction>());

        // Before selection ACK arrives, pin @2 -> @2 moves to index 0, @1 moves to index 1.
        mux.emitWindows([
          _win('@2', 0, 'agent', pinned: true),
          _win('@1', 1, 'shell', active: true),
        ]);
        await tester.pump();

        // Invoke keyboard close (⌘W): must target @2 ("agent"), NEVER @1 ("shell")!
        final closeFuture = fixture.invokeCloseActiveFromKeyboard();
        await tester.pumpAndSettle();
        expect(find.text('Close pinned window?'), findsOneWidget);
        expect(
          find.textContaining('Close pinned window “agent”'),
          findsOneWidget,
        );

        await tester.tap(find.text('Close window'));
        await tester.pumpAndSettle();
        await closeFuture;

        final closeAction = fixture.actions
            .whereType<TmuxCloseWindowAction>()
            .single;
        expect(closeAction.windowId, '@2');
      },
    );

    testWidgets(
      'Back-layer helper exits Arrange first while keeping the bar expanded, and collapsed rail keys stay bound to stableKey',
      (tester) async {
        final mux = _FakeLayoutMuxService([
          _win('@1', 0, 'alpha', active: true),
          _win('@2', 1, 'beta'),
        ]);
        addTearDown(mux.dispose);

        final fixture = await _pumpBarHost(
          tester,
          mux: mux,
          placement: TmuxBarPlacement.sidebar,
          initiallyExpanded: false,
        );

        // Collapsed rail keys outermost item and tap target by stableKey.
        expect(
          find.byKey(const ValueKey('tmux-sidebar-window-item-@1')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('tmux-sidebar-window-tap-@2')),
          findsOneWidget,
        );

        // Expand sidebar and enter Arrange mode.
        await tester.tap(find.byKey(const ValueKey('tmux-handle-bar')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('mux-bar-arrange-button')));
        await tester.pumpAndSettle();

        expect(fixture.arrangingChanges, [true]);
        expect(find.text('Done'), findsOneWidget);

        // First Back exits Arrange only and leaves the bar expanded.
        expect(fixture.exitArrangeIfArranging(), isTrue);
        await tester.pumpAndSettle();
        expect(fixture.arrangingChanges, [true, false]);
        expect(fixture.isExpanded(), isTrue);
        expect(find.text('Arrange'), findsOneWidget);

        // Second check reports false so TerminalScreen collapses the bar next.
        expect(fixture.exitArrangeIfArranging(), isFalse);
      },
    );

    testWidgets(
      'sidebar stays expanded on window selection while bottom overlay collapses',
      (tester) async {
        final sidebarMux = _FakeLayoutMuxService([
          _win('@1', 0, 'shell', active: true),
          _win('@2', 1, 'agent'),
        ]);
        addTearDown(sidebarMux.dispose);

        final sidebar = await _pumpBarHost(
          tester,
          mux: sidebarMux,
          placement: TmuxBarPlacement.sidebar,
          initiallyExpanded: true,
        );

        await tester.tap(find.text('agent'));
        await tester.pump();
        expect(sidebar.actions.single, isA<TmuxSwitchWindowAction>());
        expect(sidebar.isExpanded(), isTrue);

        await tester.tap(find.text('shell'));
        await tester.pump();
        expect(sidebar.isExpanded(), isTrue);

        await tester.tap(find.byIcon(Icons.chevron_left));
        await tester.pump();
        expect(sidebar.isExpanded(), isFalse);

        final overlayMux = _FakeLayoutMuxService([
          _win('@1', 0, 'shell', active: true),
          _win('@2', 1, 'agent'),
        ]);
        addTearDown(overlayMux.dispose);

        final overlay = await _pumpBarHost(
          tester,
          mux: overlayMux,
          placement: TmuxBarPlacement.bottomOverlay,
          initiallyExpanded: true,
        );

        await tester.tap(find.text('agent'));
        await tester.pump();
        expect(overlay.actions.single, isA<TmuxSwitchWindowAction>());
        expect(overlay.isExpanded(), isFalse);
      },
    );
  });
}

class _BarHostResult {
  final actions = <TmuxNavigatorAction>[];
  final sidebarDragOffsets = <double>[];
  final arrangingChanges = <bool>[];
  late Future<void> Function() invokeCloseActiveFromKeyboard;
  late bool Function() exitArrangeIfArranging;
  late bool Function() isExpanded;
}

Future<_BarHostResult> _pumpBarHost(
  WidgetTester tester, {
  required _FakeLayoutMuxService mux,
  required TmuxBarPlacement placement,
  required bool initiallyExpanded,
  TextDirection direction = TextDirection.ltr,
  ThemeData? theme,
  double availableHeight = 420,
  FakeAcpSessionManager? manager,
  _InboxBridges? bridges,
}) async {
  final result = _BarHostResult();
  final session = _session();
  final acpManager = manager ?? FakeAcpSessionManager();
  final mockTmux = MockTmuxService();
  when(() => mockTmux.prefetchInstalledAgentTools(any()))
      .thenAnswer((_) async {});
  final mockPresets = MockAgentLaunchPresetService();
  when(() => mockPresets.getPresetForHost(any())).thenAnswer((_) async => null);
  final mockNotifications = _MockLocalNotificationService();
  when(() => mockNotifications.clearWindowNotification(any()))
      .thenAnswer((_) async {});

  final database = AppDatabase.forTesting(NativeDatabase.memory());
  addTearDown(database.close);
  final barKey = GlobalKey();
  var expanded = initiallyExpanded;
  result
    ..invokeCloseActiveFromKeyboard = (() =>
        closeTmuxExpandableBarActiveWindowForTesting(barKey))
    ..exitArrangeIfArranging = (() =>
        exitTmuxExpandableBarArrangeForTesting(barKey))
    ..isExpanded = (() => expanded);

  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        databaseProvider.overrideWithValue(database),
        tmuxServiceProvider.overrideWithValue(mockTmux),
        agentLaunchPresetServiceProvider.overrideWithValue(mockPresets),
        localNotificationServiceProvider.overrideWithValue(mockNotifications),
        if (bridges != null)
          connectionBridgeMetadataProvider.overrideWith(() => bridges),
        acpSessionManagerProvider.overrideWithValue(acpManager),
        acpSessionManagerStateProvider.overrideWith((ref) => acpManager.states),
        hostNotificationPrefsProvider(7)
            .overrideWith((ref) => Stream.value(const HostNotificationPrefs())),
        confirmMuxWindowCloseNotifierProvider.overrideWith(
          _AlwaysConfirmCloseNotifier.new,
        ),
      ],
      child: MaterialApp(
        theme: theme,
        builder: (_, child) =>
            Directionality(textDirection: direction, child: child!),
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setHostState) => Consumer(
              builder: (context, ref, _) => Align(
                alignment: placement == TmuxBarPlacement.sidebar
                    ? Alignment.centerLeft
                    : Alignment.bottomCenter,
                child: SizedBox(
                  width: placement == TmuxBarPlacement.sidebar
                      ? (expanded ? 260 : 56)
                      : 390,
                  height: placement == TmuxBarPlacement.sidebar ? 600 : null,
                  child: buildTmuxExpandableBarTestHost(
                    barKey: barKey,
                    session: session,
                    tmuxSessionName: 'work',
                    availableHeight: availableHeight,
                    placement: placement,
                    initiallyExpanded: initiallyExpanded,
                    ref: ref,
                    remoteMultiplexerService: mux,
                    activeMuxBackend: RemoteMuxBackend.monkeyMux,
                    onAction: (action) async => result.actions.add(action),
                    onExpandedChanged: (next) =>
                        setHostState(() => expanded = next),
                    onArrangingChanged: result.arrangingChanges.add,
                    onSidebarDragOffsetChanged: result.sidebarDragOffsets.add,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return result;
}

class _MockLocalNotificationService extends Mock
    implements LocalNotificationService {}
