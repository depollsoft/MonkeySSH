import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/agent_launch_preset.dart';
import 'package:monkeyssh/domain/models/host_notifications.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/models/tmux_state.dart';
import 'package:monkeyssh/domain/models/window_linked_artifact.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/agent_launch_preset_service.dart';
import 'package:monkeyssh/domain/services/host_notification_prefs_reader.dart';
import 'package:monkeyssh/domain/services/local_notification_service.dart';
import 'package:monkeyssh/domain/services/remote_multiplexer_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/domain/services/tmux_service.dart';
import 'package:monkeyssh/presentation/controllers/acp_chat_actions_controller.dart';
import 'package:monkeyssh/presentation/providers/entity_list_providers.dart';
import 'package:monkeyssh/presentation/screens/terminal_screen.dart';
import 'package:monkeyssh/presentation/widgets/linked_artifact_pill.dart';
import 'package:monkeyssh/presentation/widgets/linked_artifacts_sheet.dart';
import 'package:monkeyssh/presentation/widgets/tmux_window_navigator.dart';

const _openPr = WindowLinkedArtifact(
  kind: LinkedArtifactKind.pullRequest,
  url: 'https://github.com/depollsoft/MonkeySSH/pull/482',
  title: 'Fix reconnect after sleep',
  repo: 'depollsoft/MonkeySSH',
  number: 482,
  status: LinkedArtifactStatus.open,
  createdAtEpochSeconds: 1700000200,
  updatedAtEpochSeconds: 1700000250,
);

const _draftPr = WindowLinkedArtifact(
  kind: LinkedArtifactKind.pullRequest,
  url: 'https://github.com/depollsoft/MonkeySSH/pull/483',
  title: 'Draft follow-up cleanup',
  repo: 'depollsoft/MonkeySSH',
  number: 483,
  status: LinkedArtifactStatus.draft,
  createdAtEpochSeconds: 1700000300,
  updatedAtEpochSeconds: 1700000350,
);

const _preview = WindowLinkedArtifact(
  kind: LinkedArtifactKind.preview,
  url: 'https://preview.example.com/android-482',
  title: 'Android preview build',
  status: LinkedArtifactStatus.ready,
  createdAtEpochSeconds: 1700000100,
  updatedAtEpochSeconds: 1700000150,
);

const _unfamiliarPr = WindowLinkedArtifact(
  kind: LinkedArtifactKind.pullRequest,
  url: 'https://git.corp.internal/team/app/pull/19',
  title: 'Internal mirror PR',
  repo: 'team/app',
  number: 19,
  status: LinkedArtifactStatus.open,
  createdAtEpochSeconds: 1700000100,
);

Widget _wrap(Widget child, {Brightness brightness = Brightness.dark}) =>
    MaterialApp(
      theme: FluttyTheme.light,
      darkTheme: FluttyTheme.dark,
      themeMode: brightness == Brightness.dark
          ? ThemeMode.dark
          : ThemeMode.light,
      home: Scaffold(body: Center(child: child)),
    );

class _FakeMuxService extends Fake implements RemoteMultiplexerService {
  _FakeMuxService(this.windows);

  final List<TmuxWindow> windows;

  @override
  Future<List<TmuxWindow>> listWindows(
    SshSession session,
    String sessionName, {
    String? extraFlags,
  }) async => windows;

  @override
  Stream<TmuxWindowChangeEvent> watchWindowChanges(
    SshSession session,
    String sessionName, {
    String? extraFlags,
  }) => const Stream<TmuxWindowChangeEvent>.empty();
}

class _FakeSshSession extends Fake implements SshSession {
  @override
  int get connectionId => 7;

  @override
  int get hostId => 1;

  @override
  String? get remoteMuxSessionName => 'MonkeySSH';

  @override
  RemoteMuxBackend? get remoteMuxBackend => RemoteMuxBackend.monkeyMux;
}

class _FakeLocalNotifications extends Fake implements LocalNotificationService {
  @override
  Future<void> clearWindowNotification(int notificationId) async {}
}

class _FakeAcpManager extends Fake implements AcpSessionManager {
  @override
  AcpSessionManagerState get state => AcpSessionManagerState();

  @override
  Stream<AcpSessionManagerState> get states =>
      Stream.value(AcpSessionManagerState());
}

class _FakeTmuxService extends Fake implements TmuxService {
  @override
  Future<void> prefetchInstalledAgentTools(SshSession session) async {}
}

class _FakePresetService extends Fake implements AgentLaunchPresetService {
  @override
  Future<AgentLaunchPreset?> getPresetForHost(int hostId) async => null;
}

void main() {
  group('LinkedArtifactPill', () {
    testWidgets('single recognized PR opens externally on tap, sheet on hold', (
      tester,
    ) async {
      Uri? launched;
      var sheetOpened = 0;

      await tester.pumpWidget(
        _wrap(
          LinkedArtifactPill(
            artifacts: const [_openPr],
            onOpenUrl: (uri) async => launched = uri,
            onOpenSheet: () => sheetOpened++,
          ),
        ),
      );

      expect(find.text('#482'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('linked-artifact-pill')));
      await tester.pump();
      expect(launched, Uri.parse(_openPr.url));
      expect(sheetOpened, 0);

      await tester.longPress(
        find.byKey(const ValueKey('linked-artifact-pill')),
      );
      await tester.pump();
      expect(sheetOpened, 1);
    });

    testWidgets('unfamiliar-host PR opens sheet before external navigation', (
      tester,
    ) async {
      Uri? launched;
      var sheetOpened = 0;

      await tester.pumpWidget(
        _wrap(
          LinkedArtifactPill(
            artifacts: const [_unfamiliarPr],
            onOpenUrl: (uri) async => launched = uri,
            onOpenSheet: () => sheetOpened++,
          ),
        ),
      );

      await tester.tap(find.byKey(const ValueKey('linked-artifact-pill')));
      await tester.pump();
      expect(launched, isNull);
      expect(sheetOpened, 1);
    });

    testWidgets('multi-artifact pill displays primary + extra count', (
      tester,
    ) async {
      var sheetOpened = 0;
      await tester.pumpWidget(
        _wrap(
          LinkedArtifactPill(
            artifacts: const [_openPr, _draftPr, _preview],
            onOpenSheet: () => sheetOpened++,
          ),
        ),
      );

      expect(find.text('#483'), findsOneWidget);
      expect(find.text('+2'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('linked-artifact-pill')));
      await tester.pump();
      expect(sheetOpened, 1);
    });

    testWidgets('compact mode keeps 44x44 minimum hit target', (tester) async {
      await tester.pumpWidget(
        _wrap(
          LinkedArtifactPill(
            artifacts: const [_openPr],
            compact: true,
            onOpenSheet: () {},
          ),
        ),
      );

      expect(find.text('#482'), findsNothing);
      final size = tester.getSize(
        find.byKey(const ValueKey('linked-artifact-pill')),
      );
      expect(size.width, greaterThanOrEqualTo(44));
      expect(size.height, greaterThanOrEqualTo(44));
    });

    testWidgets('does not overflow at 1.3x text scale', (tester) async {
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(textScaler: TextScaler.linear(1.3)),
          child: _wrap(
            LinkedArtifactPill(
              artifacts: const [_openPr, _preview],
              onOpenSheet: () {},
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      expect(find.text('#482'), findsOneWidget);
      expect(find.text('+1'), findsOneWidget);
    });
  });

  group('LinkedArtifactsSheet', () {
    testWidgets('lists items, copies URL, opens link, and supports hide/undo', (
      tester,
    ) async {
      final opened = <Uri>[];
      final removed = <String>[];
      final restored = <String>[];
      String? copiedText;

      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.setData') {
            copiedText =
                (call.arguments as Map<Object?, Object?>)['text'] as String?;
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );

      await tester.pumpWidget(
        _wrap(
          LinkedArtifactsSheet(
            artifacts: const [_openPr, _preview],
            onOpenUrl: (uri) async => opened.add(uri),
            onRemove: (artifact) async {
              removed.add(artifact.url);
              return true;
            },
            onRestore: (artifact) async {
              restored.add(artifact.url);
              return true;
            },
          ),
        ),
      );

      expect(find.text('linked artifacts'), findsOneWidget);
      expect(find.text('Fix reconnect after sleep'), findsOneWidget);
      expect(find.text('depollsoft/MonkeySSH'), findsOneWidget);
      expect(find.text('#482'), findsOneWidget);
      expect(find.text(' · Open'), findsOneWidget);
      expect(find.text('Android preview build'), findsOneWidget);
      expect(find.text('Preview'), findsOneWidget);
      expect(find.text(' · Ready'), findsOneWidget);

      await tester.tap(
        find.byKey(ValueKey('linked-artifact-row-${_openPr.canonicalKey}')),
      );
      await tester.pump();
      expect(opened, [Uri.parse(_openPr.url)]);

      await tester.tap(
        find.byKey(ValueKey('linked-artifact-copy-${_openPr.canonicalKey}')),
      );
      await tester.pump();
      expect(copiedText, _openPr.url);
      expect(find.text('Copied URL to clipboard'), findsOneWidget);

      await tester.tap(
        find.byKey(ValueKey('linked-artifact-hide-${_preview.canonicalKey}')),
      );
      await tester.pumpAndSettle();
      expect(removed, [_preview.url]);
      expect(find.text('Android preview build'), findsNothing);
      expect(find.text('Hidden from this chat'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('linked-artifacts-undo')));
      await tester.pumpAndSettle();
      expect(restored, [_preview.url]);
      expect(find.text('Android preview build'), findsOneWidget);
    });
  });

  group('Shared handle trailing budget & window rows', () {
    test(
      'compacts artifact before squeezing urgent activity on narrow phone',
      () {
        // Standard 390px iPhone handle inner width (~350px).
        final routine = resolveTmuxHandleTrailingLayout(
          rowWidth: 350,
          leadingWidth: 36,
          leadingGap: 6,
          chevronExtent: 28,
          hasActivity: true,
          activityNeedsInput: false,
          hasArtifact: true,
          fullArtifactWidth: 74,
          compactArtifactWidth: 44,
        );
        expect(routine.showActivity, isTrue);
        expect(routine.showArtifact, isTrue);
        expect(routine.compactArtifact, isFalse);

        // Urgent activity + wider multi-PR pill compacts PR to icon-only.
        final urgent = resolveTmuxHandleTrailingLayout(
          rowWidth: 350,
          leadingWidth: 36,
          leadingGap: 6,
          chevronExtent: 28,
          hasActivity: true,
          activityNeedsInput: true,
          hasArtifact: true,
          fullArtifactWidth: 104,
          compactArtifactWidth: 44,
        );
        expect(urgent.showActivity, isTrue);
        expect(urgent.showArtifact, isTrue);
        expect(urgent.compactArtifact, isTrue);

        // Ultra-narrow bar drops artifact to overflow so urgent activity fits.
        final tiny = resolveTmuxHandleTrailingLayout(
          rowWidth: 220,
          leadingWidth: 36,
          leadingGap: 6,
          chevronExtent: 28,
          hasActivity: true,
          activityNeedsInput: true,
          hasArtifact: true,
          fullArtifactWidth: 80,
          compactArtifactWidth: 44,
        );
        expect(tiny.showActivity, isTrue);
        expect(tiny.showArtifact, isFalse);
      },
    );

    testWidgets(
      'MuxWindowRow renders passive indicator and opens artifacts from context menu even without layout editing',
      (tester) async {
        var openedArtifacts = 0;
        const window = TmuxWindow(
          id: '@1',
          index: 0,
          name: 'Codex',
          isActive: true,
          linkedArtifacts: [_openPr, _preview],
        );

        await tester.pumpWidget(
          _wrap(
            SizedBox(
              width: 360,
              child: MuxWindowRow(
                presentation: MuxWindowPresentation.window(
                  window,
                  isActive: true,
                ),
                onTap: () {},
                onClose: () {},
                onOpenLinkedArtifacts: () => openedArtifacts++,
              ),
            ),
          ),
        );

        expect(
          find.byKey(const ValueKey('tmux-window-artifact-indicator-0')),
          findsOneWidget,
        );

        await tester.longPress(find.byType(MuxWindowRow));
        await tester.pumpAndSettle();
        expect(find.text('Linked artifacts (2)'), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey('mux-window-menu-linked-artifacts')),
        );
        await tester.pumpAndSettle();
        expect(openedArtifacts, 1);
      },
    );

    testWidgets(
      'collapsed MonkeyMux handle bar shows PR pill and hides it when expanded',
      (tester) async {
        const window = TmuxWindow(
          id: '@1',
          index: 0,
          name: 'Codex',
          isActive: true,
          linkedArtifacts: [_openPr],
        );
        final service = _FakeMuxService(const [window]);
        final session = _FakeSshSession();
        final actions = AcpChatActionsController();
        addTearDown(actions.dispose);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              allHostsProvider.overrideWith((ref) => Stream.value(const [])),
              hostNotificationPrefsProvider(1).overrideWith(
                (ref) => Stream.value(const HostNotificationPrefs()),
              ),
              localNotificationServiceProvider.overrideWithValue(
                _FakeLocalNotifications(),
              ),
              acpSessionManagerProvider.overrideWithValue(_FakeAcpManager()),
              acpSessionManagerStateProvider.overrideWith(
                (ref) => Stream.value(AcpSessionManagerState()),
              ),
              tmuxServiceProvider.overrideWithValue(_FakeTmuxService()),
              agentLaunchPresetServiceProvider.overrideWithValue(
                _FakePresetService(),
              ),
            ],
            child: MaterialApp(
              theme: FluttyTheme.light,
              darkTheme: FluttyTheme.dark,
              themeMode: ThemeMode.dark,
              home: Scaffold(
                body: Consumer(
                  builder: (context, ref, _) => Align(
                    alignment: Alignment.bottomCenter,
                    child: SizedBox(
                      width: 390,
                      child: buildTmuxExpandableBarTestHost(
                        ref: ref,
                        session: session,
                        remoteMultiplexerService: service,
                        activeMuxBackend: RemoteMuxBackend.monkeyMux,
                        initiallyExpanded: false,
                        nativeChatActions: actions,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('tmux-handle-artifact-pill')),
          findsOneWidget,
        );
        expect(find.text('#482'), findsOneWidget);

        // Expanding hides the handle pill so the header names the workspace.
        await tester.tap(find.textContaining('Codex'));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('tmux-handle-artifact-pill')),
          findsNothing,
        );
      },
    );

    testWidgets(
      'collapsed handle compacts artifact pill when urgent activity needs space',
      (tester) async {
        final key = AcpSessionKey.of(
          hostId: 1,
          providerId: 'builtin:codex-acp',
          bridgeId: 'bridge-1',
          acpSessionId: 'sess-1',
        );
        const window = TmuxWindow(
          id: '@1',
          index: 0,
          name: 'Codex',
          isActive: true,
          nativeAcpBridgeId: 'bridge-1',
          nativeAcpProviderId: 'builtin:codex-acp',
          nativeAcpSessionId: 'sess-1',
          linkedArtifacts: [_openPr, _draftPr, _preview],
        );
        final service = _FakeMuxService(const [window]);
        final session = _FakeSshSession();
        final actions = AcpChatActionsController();
        final chipOwner = Object();
        actions
          ..attach(
            chipOwner,
            openSearch: () {},
            exportTranscript: () {},
            resumeSession: () {},
          )
          ..updateActivityChip(
            chipOwner,
            AcpChatActivityChip(
              label: 'Input needed',
              icon: Icons.help_outline_rounded,
              needsInput: true,
              onTap: () {},
            ),
          );
        addTearDown(actions.dispose);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              allHostsProvider.overrideWith((ref) => Stream.value(const [])),
              hostNotificationPrefsProvider(1).overrideWith(
                (ref) => Stream.value(const HostNotificationPrefs()),
              ),
              localNotificationServiceProvider.overrideWithValue(
                _FakeLocalNotifications(),
              ),
              acpSessionManagerProvider.overrideWithValue(_FakeAcpManager()),
              acpSessionManagerStateProvider.overrideWith(
                (ref) => Stream.value(AcpSessionManagerState()),
              ),
              tmuxServiceProvider.overrideWithValue(_FakeTmuxService()),
              agentLaunchPresetServiceProvider.overrideWithValue(
                _FakePresetService(),
              ),
            ],
            child: MaterialApp(
              theme: FluttyTheme.light,
              darkTheme: FluttyTheme.dark,
              themeMode: ThemeMode.dark,
              home: Scaffold(
                body: Consumer(
                  builder: (context, ref, _) => Align(
                    alignment: Alignment.bottomCenter,
                    child: SizedBox(
                      width: 375,
                      child: buildTmuxExpandableBarTestHost(
                        ref: ref,
                        session: session,
                        remoteMultiplexerService: service,
                        activeMuxBackend: RemoteMuxBackend.monkeyMux,
                        activeNativeAcpSessionKey: key,
                        initiallyExpanded: false,
                        nativeChatActions: actions,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Input needed'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('tmux-handle-artifact-pill')),
          findsOneWidget,
        );
        // Urgent activity keeps its label while the multi-artifact pill
        // compacts cleanly to icon-only without clipping the PR number.
        expect(find.text('#483'), findsNothing);
      },
    );
  });
}
