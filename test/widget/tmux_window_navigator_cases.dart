// ignore_for_file: public_member_api_docs

import 'dart:async';

import 'package:clock/clock.dart';
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_provider.dart';
import 'package:monkeyssh/domain/models/acp_recent_session.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/domain/models/agent_launch_preset.dart';
import 'package:monkeyssh/domain/models/agent_usage_rings.dart';
import 'package:monkeyssh/domain/models/host_agent_features.dart';
import 'package:monkeyssh/domain/models/host_cli_launch_preferences.dart';
import 'package:monkeyssh/domain/models/host_notifications.dart';
import 'package:monkeyssh/domain/models/host_project.dart';
import 'package:monkeyssh/domain/models/monetization.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/models/terminal_program_status.dart';
import 'package:monkeyssh/domain/models/terminal_progress.dart';
import 'package:monkeyssh/domain/models/terminal_theme.dart' show contrastRatio;
import 'package:monkeyssh/domain/models/terminal_themes.dart';
import 'package:monkeyssh/domain/models/tmux_state.dart';
import 'package:monkeyssh/domain/services/acp_provider_service.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/agent_launch_preset_service.dart';
import 'package:monkeyssh/domain/services/agent_session_discovery_service.dart';
import 'package:monkeyssh/domain/services/app_permission_service.dart';
import 'package:monkeyssh/domain/services/hidden_agent_tools.dart';
import 'package:monkeyssh/domain/services/host_agent_features_service.dart';
import 'package:monkeyssh/domain/services/host_notification_prefs_reader.dart';
import 'package:monkeyssh/domain/services/local_notification_service.dart';
import 'package:monkeyssh/domain/services/monkeymux_acp_bridge_service.dart'
    show acpExecutableProbeCompleteMarker;
import 'package:monkeyssh/domain/services/settings_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/domain/services/terminal_notification.dart';
import 'package:monkeyssh/domain/services/tmux_service.dart';
import 'package:monkeyssh/presentation/controllers/acp_chat_actions_controller.dart';
import 'package:monkeyssh/presentation/controllers/acp_composer_controller.dart';
import 'package:monkeyssh/presentation/providers/agent_usage_rings_provider.dart';
import 'package:monkeyssh/presentation/screens/terminal_screen.dart';
import 'package:monkeyssh/presentation/shortcuts/app_shortcuts.dart';
import 'package:monkeyssh/presentation/widgets/acp_composer.dart';
import 'package:monkeyssh/presentation/widgets/acp_message_thread.dart'
    show kAcpMessageThreadPadding;
import 'package:monkeyssh/presentation/widgets/acp_mux_window_status_badge.dart';
import 'package:monkeyssh/presentation/widgets/acp_native_badge.dart';
import 'package:monkeyssh/presentation/widgets/acp_session_presentation.dart'
    show acpWindowFolderLabels;
import 'package:monkeyssh/presentation/widgets/acp_tool_chrome.dart'
    show AcpCardMetrics;
import 'package:monkeyssh/presentation/widgets/agent_tool_icon.dart';
import 'package:monkeyssh/presentation/widgets/agent_usage_rings.dart';
import 'package:monkeyssh/presentation/widgets/mux_window_label.dart';
import 'package:monkeyssh/presentation/widgets/mux_window_status_badge.dart';
import 'package:monkeyssh/presentation/widgets/panel_header.dart';
import 'package:monkeyssh/presentation/widgets/premium_badge.dart';
import 'package:monkeyssh/presentation/widgets/tmux_window_navigator.dart';
import 'package:monkeyssh/presentation/widgets/tmux_window_status_badge.dart';

import '../helpers/mocks.dart';
import '../helpers/powershell_test_helpers.dart';
import '../helpers/tooltip_finder.dart';
import '../support/fake_acp_session_manager.dart';

Finder _windowsHeader() => find.byWidgetPredicate(
  (widget) => widget is PanelHeader && widget.title == 'windows',
);

class _TestConfirmMuxWindowCloseNotifier extends ConfirmMuxWindowCloseNotifier {
  @override
  bool build() => true;

  @override
  Future<void> setEnabled({required bool enabled}) async {
    state = enabled;
  }
}

class _ConfirmCloseHost extends ConsumerStatefulWidget {
  const _ConfirmCloseHost();

  @override
  ConsumerState<_ConfirmCloseHost> createState() => _ConfirmCloseHostState();
}

class _ConfirmCloseHostState extends ConsumerState<_ConfirmCloseHost> {
  var _confirmedCount = 0;

  @override
  Widget build(BuildContext context) => Scaffold(
    body: Column(
      children: [
        FilledButton(
          onPressed: () async {
            if (await confirmMuxWindowClose(
                  context: context,
                  ref: ref,
                  title: 'shell',
                ) &&
                mounted) {
              setState(() => _confirmedCount++);
            }
          },
          child: const Text('Request close'),
        ),
        Text('confirmed $_confirmedCount'),
      ],
    ),
  );
}

void registerTmuxWindowNavigatorTests() {
  group('tmux_window_navigator', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    // Widget tests do not run the native plugin registrant.
    AndroidFlutterLocalNotificationsPlugin.registerWith();

    testWidgets('native mux handle shows provider icon without window number', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: Center(
                child: buildNativeAcpHandleIcon(
                  theme: Theme.of(context),
                  tool: AgentLaunchTool.cursorAgent,
                ),
              ),
            ),
          ),
        ),
      );

      expect(
        find.byKey(const ValueKey('native-acp-handle-icon')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('native-acp-handle-indicator')),
        findsOneWidget,
      );
      expect(
        tester
            .widget<AgentToolIcon>(
              find.byKey(const ValueKey('native-acp-handle-icon')),
            )
            .tool,
        AgentLaunchTool.cursorAgent,
      );
    });

    group('TmuxWindowStatusBadge', () {
      testWidgets('shows waiting for the active idle window', (tester) async {
        const window = TmuxWindow(
          index: 0,
          name: 'claude',
          isActive: true,
          currentCommand: 'claude',
          idleSeconds: 120,
        );

        await tester.pumpWidget(
          const MaterialApp(
            home: Scaffold(
              body: Center(child: TmuxWindowStatusBadge(window: window)),
            ),
          ),
        );

        expect(find.text('waiting'), findsOneWidget);
        expect(find.byIcon(Icons.hourglass_bottom), findsOneWidget);
      });

      testWidgets('shows running for the active window by default', (
        tester,
      ) async {
        const window = TmuxWindow(index: 0, name: 'vim', isActive: true);

        await tester.pumpWidget(
          const MaterialApp(
            home: Scaffold(
              body: Center(child: TmuxWindowStatusBadge(window: window)),
            ),
          ),
        );

        expect(find.text('running'), findsOneWidget);
        expect(find.byIcon(Icons.play_arrow), findsOneWidget);
      });

      testWidgets('shows what a blocked program reported over an alert', (
        tester,
      ) async {
        const window = TmuxWindow(
          index: 1,
          name: 'claude',
          isActive: false,
          flags: '#',
          programStatus: TerminalProgramStatus(
            state: TerminalProgramState.blocked,
            kind: TerminalProgramBlockedKind.permission,
            message: 'approve Bash: touch probe2.txt',
          ),
        );

        await tester.pumpWidget(
          const MaterialApp(
            home: Scaffold(
              body: Center(child: TmuxWindowStatusBadge(window: window)),
            ),
          ),
        );

        final semantics = tester.ensureSemantics();
        expect(find.text('approval'), findsOneWidget);
        expect(find.byIcon(Icons.pending_actions), findsOneWidget);
        expect(
          find.bySemanticsLabel(RegExp('^terminal window needs approval')),
          findsOneWidget,
        );
        semantics.dispose();
        expect(
          MuxWindowPresentation.window(window, isActive: false).subtitle,
          'approve Bash: touch probe2.txt',
        );
      });

      testWidgets('shows a neutral badge for a reporter without a status', (
        tester,
      ) async {
        final window = TmuxWindow(
          index: 2,
          name: 'claude',
          isActive: true,
          currentCommand: 'claude',
          lastActivityEpochSeconds:
              DateTime.now().millisecondsSinceEpoch ~/ 1000,
          programStatusReporter: true,
        );

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Center(child: TmuxWindowStatusBadge(window: window)),
            ),
          ),
        );

        final semantics = tester.ensureSemantics();
        expect(find.text('no status'), findsOneWidget);
        expect(find.text('running'), findsNothing);
        expect(find.byIcon(Icons.more_horiz), findsOneWidget);
        expect(
          find.bySemanticsLabel(
            RegExp('^terminal window has not reported a status'),
          ),
          findsOneWidget,
        );
        semantics.dispose();
      });

      testWidgets('shows reported working and done states', (tester) async {
        for (final (status, label, icon) in [
          (
            const TerminalProgramStatus(state: TerminalProgramState.working),
            'working',
            Icons.play_arrow,
          ),
          (
            const TerminalProgramStatus(state: TerminalProgramState.done),
            'done',
            Icons.check_circle_outline,
          ),
        ]) {
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: Center(
                  child: TmuxWindowStatusBadge(
                    window: TmuxWindow(
                      index: 0,
                      name: 'claude',
                      isActive: false,
                      idleSeconds: 120,
                      programStatus: status,
                    ),
                  ),
                ),
              ),
            ),
          );

          expect(find.text(label), findsOneWidget);
          expect(find.byIcon(icon), findsOneWidget);
          expect(find.text('waiting'), findsNothing);
        }
      });

      testWidgets('uses high-contrast container colors for alert badges', (
        tester,
      ) async {
        const scheme = ColorScheme.light(
          errorContainer: Color(0xFF112233),
          onErrorContainer: Color(0xFFF1E2D3),
        );
        const window = TmuxWindow(
          index: 2,
          name: 'logs',
          isActive: false,
          flags: '#!',
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(colorScheme: scheme),
            home: const Scaffold(
              body: Center(child: TmuxWindowStatusBadge(window: window)),
            ),
          ),
        );

        final badge = tester.widget<DecoratedBox>(
          find.byType(DecoratedBox).first,
        );
        final decoration = badge.decoration as BoxDecoration;
        final icon = tester.widget<Icon>(
          find.byIcon(Icons.notifications_active),
        );
        final text = tester.widget<Text>(find.text('alert'));

        expect(decoration.color, scheme.errorContainer);
        expect(icon.color, scheme.onErrorContainer);
        expect(text.style?.color, scheme.onErrorContainer);
      });
    });

    testWidgets('Don’t ask me again disables future mux close prompts', (
      tester,
    ) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            confirmMuxWindowCloseNotifierProvider.overrideWith(
              _TestConfirmMuxWindowCloseNotifier.new,
            ),
          ],
          child: const MaterialApp(home: _ConfirmCloseHost()),
        ),
      );

      await tester.tap(find.text('Request close'));
      await tester.pumpAndSettle();
      expect(find.text('Close window?'), findsOneWidget);
      expect(find.text('Don’t ask me again'), findsOneWidget);
      await tester.tap(find.text('Don’t ask me again'));
      await tester.tap(find.widgetWithText(FilledButton, 'Close window'));
      await tester.pumpAndSettle();

      expect(find.text('confirmed 1'), findsOneWidget);
      final container = ProviderScope.containerOf(
        tester.element(find.byType(_ConfirmCloseHost)),
      );
      expect(container.read(confirmMuxWindowCloseNotifierProvider), isFalse);

      await tester.tap(find.text('Request close'));
      await tester.pumpAndSettle();
      expect(find.text('Close window?'), findsNothing);
      expect(find.text('confirmed 2'), findsOneWidget);
    });

    testWidgets('saved close preference is honored on the first app frame', (
      tester,
    ) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      await SettingsService(db)
          .setBool(SettingKeys.confirmMuxWindowClose, value: false);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [databaseProvider.overrideWithValue(db)],
          child: const MaterialApp(home: _ConfirmCloseHost()),
        ),
      );

      await tester.tap(find.text('Request close'));
      await tester.pumpAndSettle();

      expect(find.text('Close window?'), findsNothing);
      expect(find.text('confirmed 1'), findsOneWidget);
    });

    testWidgets('a long title wraps beside the colored inline status', (
      tester,
    ) async {
      final session = fakeAcpSession(
        title: 'Restore the previous workspace after reconnecting',
        promptStatus: AcpPromptStatus.streaming,
      );
      final row = MuxWindowRow(
        inBar: true,
        presentation: MuxWindowPresentation.session(
          session,
          index: 12,
          isActive: true,
        ),
        onTap: () {},
        onClose: () {},
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(width: 390, child: row),
            ),
          ),
        ),
      );
      final title = find.text(
        'Restore the previous workspace after reconnecting',
      );
      final status = find.text('running');
      expect(
        tester.getTopRight(title).dx,
        lessThan(tester.getTopLeft(status).dx),
      );
      expect(
        tester.getCenter(status).dy,
        closeTo(tester.getCenter(title).dy, 1),
      );
      expect(tester.getSize(title).height, greaterThan(24));
      expect(find.byIcon(Icons.play_arrow), findsOneWidget);
      final bar = find.byType(LinearProgressIndicator);
      expect(tester.widget<LinearProgressIndicator>(bar).value, isNull);
      expect(
        tester.getTopLeft(bar).dy,
        greaterThan(tester.getBottomLeft(title).dy),
      );
      expect(
        tester.getSize(findTooltip(RegExp('^Close window “'))).shortestSide,
        greaterThanOrEqualTo(48),
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('the native badge and number share a single folder hint', (
      tester,
    ) async {
      final session = fakeAcpSession(
        title: 'Review changes',
        cwd: r'C:\work\project',
      );
      final hint = '${session.providerLabel} · ${session.cwd}';
      var taps = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: MuxWindowRow(
                presentation: MuxWindowPresentation.session(
                  session,
                  index: 3,
                  isActive: false,
                ),
                onTap: () => taps++,
                onClose: () {},
              ),
            ),
          ),
        ),
      );
      final icon = find.byType(AgentToolIcon);
      expect(find.text(hint), findsNothing);
      for (final point in [
        tester.getCenter(icon),
        tester.getCenter(find.text('3')),
      ]) {
        await tester.longPressAt(point);
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.text(hint, findRichText: true), findsOneWidget);
        expect(find.text('Native agent', findRichText: true), findsNothing);
        await tester.pump(const Duration(seconds: 3));
        await tester.pump(const Duration(milliseconds: 300));
      }
      expect(taps, 0);
      await tester.tapAt(tester.getCenter(icon));
      expect(taps, 1);
    });

    testWidgets('two-digit indices stay whole at large text sizes', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(320, 640),
              textScaler: TextScaler.linear(2),
            ),
            child: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: SizedBox(
                  width: 320,
                  child: MuxWindowRow(
                    inBar: true,
                    presentation: MuxWindowPresentation.session(
                      fakeAcpSession(title: 'A longer session title'),
                      index: 12,
                      isActive: false,
                    ),
                    onTap: () {},
                    onClose: () {},
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      final digits = find.text('12');
      final label = tester.widget<Text>(digits);
      expect(label.softWrap, isFalse);
      expect(label.maxLines, 1);
      final slot = tester.getRect(
        find.byKey(ValueKey('monkeymux-acp-number-slot-${fakeAcpKey().value}')),
      );
      final glyphs = tester.getRect(digits);
      expect(slot.contains(glyphs.centerLeft), isTrue);
      expect(slot.contains(glyphs.centerRight), isTrue);
      expect(find.text('idle').hitTestable(), findsOneWidget);
      expect(
        findTooltip(RegExp('^Close window “')).hitTestable(),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('native mux badges show idle and running', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                AcpMuxWindowStatusBadge(session: fakeAcpSession()),
                AcpMuxWindowStatusBadge(
                  session: fakeAcpSession(
                    promptStatus: AcpPromptStatus.streaming,
                  ),
                ),
                const AcpMuxWindowStatusBadge(
                  fallback: AcpMuxWindowFallback.native,
                ),
              ],
            ),
          ),
        ),
      );

      expect(find.byType(MuxWindowStatusBadge), findsNWidgets(3));
      expect(find.text('idle'), findsOneWidget);
      expect(find.text('running'), findsOneWidget);
      expect(find.text('native'), findsOneWidget);
      expect(find.byIcon(Icons.circle_outlined), findsOneWidget);
      expect(find.byIcon(Icons.play_arrow), findsOneWidget);
    });

    group('shared mux presentation', () {
      test('only colliding titles with different folders need a path', () {
        AcpSessionState task(
          String id,
          String path, {
          String title = 'Review changes',
        }) => fakeAcpSession(
          key: fakeAcpKey(bridgeId: id),
          title: title,
          cwd: path,
        );
        final web = task('a', r'C:\work\web\api');
        final server = task('b', '/work/server/api/');
        final copy = task('c', r'C:\work\web\api');
        final unique = task('d', '/work/tools', title: 'Update docs');
        final labels = acpWindowFolderLabels([
          (web, null),
          (server, null),
          (copy, null),
          (unique, null),
        ]);
        expect(labels, {
          web.key: 'web/api',
          server.key: 'server/api',
          copy.key: 'web/api',
        });
        expect(acpWindowFolderLabels([(web, null), (copy, null)]), isEmpty);
        expect(acpWindowFolderLabels([(web, null), (unique, null)]), isEmpty);
        final literal = task('e', r'/work/server\api');
        expect(acpWindowFolderLabels([(server, null), (literal, null)]), {
          server.key: 'api',
          literal.key: r'server\api',
        });
      });

      test(
        'the title from a server window also disambiguates local sessions',
        () {
          final a = fakeAcpSession(
            key: fakeAcpKey(bridgeId: 'a'),
            cwd: r'C:\apps\mobile',
          );
          final b = fakeAcpSession(
            key: fakeAcpKey(bridgeId: 'b'),
            cwd: '/work/server',
          );
          expect(acpWindowFolderLabels([(a, 'Audit'), (b, 'Build')]), isEmpty);
          expect(acpWindowFolderLabels([(a, 'Audit'), (b, 'Audit')]), {
            a.key: 'mobile',
            b.key: 'server',
          });
        },
      );

      test('synthetic numbers ignore activity order and skip server-owned sessions', () {
        final first = fakeAcpSession(key: fakeAcpKey(bridgeId: 'a'));
        final second = fakeAcpSession(key: fakeAcpKey(bridgeId: 'b'));
        final server = fakeAcpSession(key: fakeAcpKey(bridgeId: 'server'));
        final windows = [
          TmuxWindow(
            index: 7,
            name: 'native',
            isActive: false,
            nativeAcpBridgeId: server.key.bridgeId,
            nativeAcpProviderId: server.key.providerId,
          ),
        ];
        final initial = MuxWindowProjection(windows, [second, server, first]);
        final refreshed = MuxWindowProjection(windows, [
          first.copyWith(lastActivityAt: DateTime(2030)),
          second,
          server,
        ]);
        expect(initial.orphanSessions.map((session) => session.key), [
          first.key,
          second.key,
        ]);
        expect(initial.nativeIndices, {
          server.key: 7,
          first.key: 8,
          second.key: 9,
        });
        expect(refreshed.nativeIndices, initial.nativeIndices);
        expect(initial.sessionForWindow(windows.single), same(server));
      });

      test(
        'untitled native sessions use their server window session label',
        () {
          final untitled = fakeAcpSession(
            key: fakeAcpKey(bridgeId: 'pi'),
            providerLabel: 'Pi',
          );
          final named = untitled.copyWith(title: 'Named over ACP');
          final window = TmuxWindow(
            index: 4,
            name: 'Pi',
            isActive: true,
            nativeAcpBridgeId: untitled.key.bridgeId,
            nativeAcpProviderId: untitled.key.providerId,
            agentSessionTitle: 'Give me a list of image files',
          );

          expect(
            MuxWindowProjection([window], [untitled]).sessionTitle(untitled),
            'Give me a list of image files',
          );
          expect(
            MuxWindowPresentation.window(
              window,
              session: untitled,
              isActive: true,
            ).title,
            'Give me a list of image files',
          );
          expect(
            MuxWindowPresentation.window(
              window,
              session: named,
              isActive: true,
            ).title,
            'Named over ACP',
          );
          expect(
            MuxWindowProjection(
              [window.copyWith(clearActiveAgentSessionMetadata: true)],
              [untitled],
            ).sessionTitle(untitled),
            'Pi',
          );
        },
      );

      test(
        'a named shell window leads with its name and keeps pane context',
        () {
          const window = TmuxWindow(
            index: 0,
            name: 'API tests',
            currentCommand: 'bash',
            paneTitle: 'devbox',
            isActive: true,
          );
          final row = MuxWindowPresentation.window(window, isActive: true);
          expect(row.title, 'API tests');
          expect(row.subtitle, 'devbox');
        },
      );

      test('a named CLI window leaves its agent name to the icon', () {
        const window = TmuxWindow(
          index: 1,
          name: 'codex',
          currentCommand: 'codex',
          agentTool: AgentLaunchTool.codex,
          agentSessionTitle: 'Review the release',
          isActive: true,
        );
        final row = MuxWindowPresentation.window(window, isActive: true);
        expect(row.title, 'Review the release');
        expect(row.tool, AgentLaunchTool.codex);
        expect(row.subtitle, isNull);
      });

      test('unattached custom native windows prefer server title, then fallbackTitle, then window name', () {
        const bridgeId = '97034497e032d18a92e4b0c22d91c423';
        const windowWithoutServerTitle = TmuxWindow(
          index: 2,
          name: 'Any agent',
          isActive: false,
          nativeAcpBridgeId: bridgeId,
          nativeAcpProviderId: 'any-agent',
        );
        final windowWithServerTitle = windowWithoutServerTitle.copyWith(
          agentSessionTitle: 'Server bridge title',
        );

        expect(
          MuxWindowPresentation.window(
            windowWithoutServerTitle,
            isActive: false,
            fallbackTitle: 'Cached recent title',
          ).title,
          'Cached recent title',
        );
        expect(
          MuxWindowPresentation.window(
            windowWithServerTitle,
            isActive: false,
            fallbackTitle: 'Cached recent title',
          ).title,
          'Server bridge title',
        );
        expect(
          MuxWindowPresentation.window(
            windowWithoutServerTitle,
            isActive: false,
            fallbackTitle: '   ',
          ).title,
          'Any agent',
        );
      });

      test('loadRecentNativeWindowTitles maps unambiguous bridge titles and omits shared bridges', () async {
        final manager = FakeAcpSessionManager()
          ..recents = [
            AcpRecentSessionRef(
              hostId: 2,
              providerId: 'builtin:any-agent',
              bridgeId: 'bridge-single',
              acpSessionId: 'session-only',
              title: 'Unambiguous title',
              cwd: '/repo',
              createdAt: DateTime(2026),
              lastActivityAt: DateTime(2026, 1, 2),
            ),
            AcpRecentSessionRef(
              hostId: 2,
              providerId: 'builtin:any-agent',
              bridgeId: 'bridge-shared-titled',
              acpSessionId: 'session-new',
              title: 'Newest title',
              cwd: '/repo',
              createdAt: DateTime(2026),
              lastActivityAt: DateTime(2026, 1, 2),
            ),
            AcpRecentSessionRef(
              hostId: 2,
              providerId: 'builtin:any-agent',
              bridgeId: 'bridge-shared-titled',
              acpSessionId: 'session-old',
              title: 'Older title',
              cwd: '/repo',
              createdAt: DateTime(2026),
              lastActivityAt: DateTime(2026),
            ),
            AcpRecentSessionRef(
              hostId: 2,
              providerId: 'builtin:any-agent',
              bridgeId: 'bridge-shared-untitled',
              acpSessionId: 'session-fork',
              cwd: '/repo',
              createdAt: DateTime(2026),
              lastActivityAt: DateTime(2026, 1, 3),
            ),
            AcpRecentSessionRef(
              hostId: 2,
              providerId: 'builtin:any-agent',
              bridgeId: 'bridge-shared-untitled',
              acpSessionId: 'session-parent',
              title: 'Parent title',
              cwd: '/repo',
              createdAt: DateTime(2026),
              lastActivityAt: DateTime(2026, 1, 2),
            ),
            AcpRecentSessionRef(
              hostId: 99,
              providerId: 'builtin:any-agent',
              bridgeId: 'bridge-other-host',
              acpSessionId: 'session-other',
              title: 'Other host title',
              cwd: '/repo',
              createdAt: DateTime(2026),
              lastActivityAt: DateTime(2026),
            ),
          ];
        addTearDown(manager.dispose);

        final titles = await loadRecentNativeWindowTitles(manager, 2);
        expect(titles, {
          ('bridge-single', 'builtin:any-agent'): 'Unambiguous title',
        });
      });

      testWidgets(
        'unseen native fallback keeps its alert and a named close target',
        (tester) async {
          final session = fakeAcpSession(title: 'Review results');
          final window = TmuxWindow(
            index: 2,
            name: 'agent',
            id: '@2',
            isActive: true,
            flags: '#',
            nativeAcpBridgeId: session.key.bridgeId,
            nativeAcpProviderId: session.key.providerId,
          );
          await tester.binding.setSurfaceSize(const Size(320, 640));
          addTearDown(() => tester.binding.setSurfaceSize(null));
          for (final local in [false, true]) {
            await tester.pumpWidget(
              MaterialApp(
                home: MediaQuery(
                  data: const MediaQueryData(
                    textScaler: TextScaler.linear(1.8),
                  ),
                  child: Scaffold(
                    body: MuxWindowRow(
                      presentation: MuxWindowPresentation.window(
                        window,
                        session: session,
                        isActive: isMuxWindowSelectedHere(
                          window,
                          local ? session.key : null,
                        ),
                      ),
                      inBar: true,
                      onTap: () {},
                      onClose: () {},
                    ),
                  ),
                ),
              ),
            );
            await tester.pumpAndSettle();
            expect(find.text('alert'), local ? findsNothing : findsOneWidget);
            expect(
              find.byIcon(Icons.notifications_active),
              local ? findsNothing : findsOneWidget,
            );
            expect(
              tester.widget<ListTile>(find.byType(ListTile)).selected,
              local,
            );
            expect(find.text('running'), findsNothing);
            final close = findTooltip('Close window “Review results”');
            expect(
              tester.getSize(close).shortestSide,
              greaterThanOrEqualTo(
                defaultTargetPlatform == TargetPlatform.iOS ? 44.0 : 48.0,
              ),
            );
            expect(tester.takeException(), isNull);
          }
        },
        variant: const TargetPlatformVariant(<TargetPlatform>{
          TargetPlatform.android,
          TargetPlatform.iOS,
        }),
      );

      for (final inBar in [false, true]) {
        testWidgets(
          'selected row contrast on the blended highlight inBar=$inBar',
          (tester) async {
            final session = fakeAcpSession(
              title: 'Review changes',
              promptStatus: AcpPromptStatus.streaming,
              plan: _halfFinishedPlan(AcpPlanPriority.high),
            );
            final presentation = MuxWindowPresentation.session(
              session,
              index: 3,
              isActive: true,
              folder: 'server/api',
            );
            final custom = TerminalThemes.monkeyDark.copyWith(
              id: 'low-contrast',
              name: 'Custom',
              isCustom: true,
              background: const Color(0xff303840),
              foreground: const Color(0xff77808b),
              cursor: const Color(0xff299282),
            );
            for (final (name, theme) in [
              ('dark', FluttyTheme.dark),
              ('light', FluttyTheme.light),
              for (final palette in [...TerminalThemes.all, custom])
                (
                  palette.name,
                  FluttyTheme.fromTerminalTheme(
                    palette,
                    brightness: palette.isDark
                        ? Brightness.dark
                        : Brightness.light,
                  ),
                ),
            ]) {
              final scheme = theme.colorScheme;
              final surface = inBar
                  ? scheme.surfaceContainerHighest
                  : scheme.surface;
              await tester.pumpWidget(
                MaterialApp(
                  key: ValueKey(name),
                  theme: theme,
                  home: Material(
                    color: surface,
                    child: MuxWindowRow(
                      presentation: presentation,
                      inBar: inBar,
                      onTap: () {},
                      onClose: () {},
                    ),
                  ),
                ),
              );
              final tile = tester.widget<ListTile>(find.byType(ListTile));
              final fill = Color.alphaBlend(tile.selectedTileColor!, surface);
              void check(
                Color color,
                String role, {
                Color? on,
                double min = 4.5,
              }) {
                final background = on ?? fill;
                expect(
                  contrastRatio(
                    Color.alphaBlend(color, background),
                    background,
                  ),
                  greaterThanOrEqualTo(min),
                  reason: '$name $role on $background',
                );
              }

              Color textColor(String text) => tester
                  .widget<RichText>(
                    find.descendant(
                      of: find.text(text),
                      matching: find.byType(RichText),
                    ),
                  )
                  .text
                  .style!
                  .color!;
              final title = textColor(presentation.title);
              check(title, 'title');
              final status = tester.widget<MuxWindowStatusBadge>(
                find.byType(MuxWindowStatusBadge),
              );
              final (_, statusFill) = legiblePillColors(
                status.foregroundColor,
                status.backgroundColor,
              );
              check(textColor('running'), 'activity', on: statusFill);
              check(
                tester.widget<Icon>(find.byIcon(Icons.play_arrow)).color!,
                'activity icon',
                on: statusFill,
              );
              check(textColor(presentation.subtitle!), 'detail');
              check(
                tester.widget<Icon>(find.byIcon(Icons.close)).color!,
                'close',
              );
              // A muted body style can pass AA yet dim the selected title.
              final surfaceInk = Color.alphaBlend(scheme.onSurface, fill);
              check(
                title,
                'title vs onSurface',
                min: contrastRatio(surfaceInk, fill),
              );
              check(
                tester.widget<AgentToolIcon>(find.byType(AgentToolIcon)).color!,
                'tool',
              );
              check(
                tester
                    .widget<AcpNativeBadge>(find.byType(AcpNativeBadge))
                    .color,
                'native badge',
                on: scheme.surfaceContainerHigh,
              );
              final progress = tester.widget<LinearProgressIndicator>(
                find.byType(LinearProgressIndicator),
              );
              final number = tester.widget<MuxWindowNumber>(
                find.byType(MuxWindowNumber),
              );
              check(textColor('3'), 'number', on: number.background);
              check(progress.color!, 'progress', min: 3);
              check(
                progress.color!,
                'progress track',
                on: progress.backgroundColor,
                min: 3,
              );
              expect(tile.selected, isTrue);
              expect(tester.takeException(), isNull);
            }
          },
        );

        for (final identity in [
          'terminal',
          'server native',
          'tracked native',
        ]) {
          for (final isActive in [false, true]) {
            testWidgets(
              '$identity row inBar=$inBar active=$isActive retains identity progress and actions',
              (tester) async {
                final session = fakeAcpSession(
                  title: 'Native work',
                  promptStatus: AcpPromptStatus.streaming,
                  plan: _halfFinishedPlan(AcpPlanPriority.high),
                );
                final window = TmuxWindow(
                  index: 3,
                  name: 'Terminal work',
                  isActive: isActive,
                  flags: '!',
                  agentTool: AgentLaunchTool.codex,
                  nativeAcpBridgeId: identity == 'server native'
                      ? session.key.bridgeId
                      : null,
                  nativeAcpProviderId: identity == 'server native'
                      ? session.key.providerId
                      : null,
                  terminalProgress: const TerminalProgress(
                    state: TerminalProgressState.normal,
                    percentage: 50,
                  ),
                );
                final presentation = identity == 'tracked native'
                    ? MuxWindowPresentation.session(
                        session,
                        index: 3,
                        isActive: isActive,
                      )
                    : MuxWindowPresentation.window(
                        window,
                        session: identity == 'server native' ? session : null,
                        isActive: isActive,
                      );
                var taps = 0;
                var closes = 0;
                await tester.pumpWidget(
                  MaterialApp(
                    home: Scaffold(
                      body: MuxWindowRow(
                        presentation: presentation,
                        inBar: inBar,
                        onTap: () => taps++,
                        onClose: () => closes++,
                      ),
                    ),
                  ),
                );
                final icon = tester.widget<AgentToolIcon>(
                  find.byType(AgentToolIcon),
                );
                final scheme = Theme.of(
                  tester.element(find.byType(MuxWindowRow)),
                ).colorScheme;
                expect(
                  icon.tool,
                  identity == 'terminal'
                      ? AgentLaunchTool.codex
                      : AgentLaunchTool.copilotCli,
                );
                expect(
                  icon.color,
                  isActive
                      ? scheme.onPrimaryContainer
                      : scheme.onSurfaceVariant,
                );
                expect(
                  find.byType(AcpNativeBadge),
                  identity == 'terminal' ? findsNothing : findsOneWidget,
                );
                expect(
                  tester
                      .widget<LinearProgressIndicator>(
                        find.byType(LinearProgressIndicator),
                      )
                      .value,
                  0.5,
                );
                expect(find.text('3'), findsOneWidget);
                if (identity == 'terminal') {
                  expect(
                    find.byIcon(Icons.notifications_active),
                    findsOneWidget,
                  );
                }
                await tester.tap(find.text(presentation.title));
                expect(taps, 1);
                final close = findTooltip(
                  'Close window “${presentation.title}”',
                );
                expect(
                  tester.getSize(close).shortestSide,
                  greaterThanOrEqualTo(
                    muxNavigatorMinTouchTarget(
                      Theme.of(tester.element(close)).platform,
                    ),
                  ),
                );
                await tester.tap(close);
                expect(closes, 1);
                expect(taps, 1);
              },
            );
          }
        }
        testWidgets(
          'unattached native window preserves terminal progress inBar=$inBar',
          (tester) async {
            final presentation = MuxWindowPresentation.window(
              const TmuxWindow(
                index: 4,
                name: 'Native',
                isActive: false,
                nativeAcpBridgeId: 'bridge',
                nativeAcpProviderId: AcpBuiltinProviderIds.codex,
                terminalProgress: TerminalProgress(
                  state: TerminalProgressState.indeterminate,
                ),
              ),
              isActive: false,
            );
            await tester.pumpWidget(
              MaterialApp(
                home: MediaQuery(
                  data: const MediaQueryData(disableAnimations: true),
                  child: Scaffold(
                    body: MuxWindowRow(
                      presentation: presentation,
                      inBar: inBar,
                      onTap: () {},
                      onClose: () {},
                    ),
                  ),
                ),
              ),
            );
            expect(
              tester
                  .widget<LinearProgressIndicator>(
                    find.byType(LinearProgressIndicator),
                  )
                  .value,
              0.5,
            );
            expect(find.text('native'), findsOneWidget);
          },
        );
      }
    });

    group('shared recent sessions', () {
      late _MockAgentSessionDiscoveryService discovery;
      late _MockTmuxService defaultTmux;
      late SshSession session;
      late AppDatabase db;
      setUp(() {
        db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        discovery = _MockAgentSessionDiscoveryService();
        defaultTmux = _MockTmuxService();
        session = _navigatorSession();
        when(() => defaultTmux.detectInstalledAgentTools(session)).thenAnswer(
          (_) async => const <AgentLaunchTool>{
            AgentLaunchTool.claudeCode,
            AgentLaunchTool.codex,
          },
        );
        when(() => defaultTmux.refreshInstalledAgentTools(session)).thenAnswer(
          (_) async => const <AgentLaunchTool>{
            AgentLaunchTool.claudeCode,
            AgentLaunchTool.codex,
          },
        );
      });
      Widget recentHost({
        required bool inBar,
        required List<TmuxWindow> windows,
        AgentWindowModePreference mode =
            AgentWindowModePreference.preferTerminal,
        bool yolo = false,
        AgentLaunchTool? tool,
        TmuxService? tmuxService,
        AcpSessionKey? activeNativeAcpSessionKey,
        FakeAcpSessionManager? acpSessionManager,
        ValueChanged<TmuxNavigatorAction>? onAction,
      }) => ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(db),
          agentSessionDiscoveryServiceProvider.overrideWithValue(discovery),
          tmuxServiceProvider.overrideWithValue(tmuxService ?? defaultTmux),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: MuxRecentSessionsSection(
                session: session,
                tmuxSessionName: 'main',
                remoteMuxBackend: RemoteMuxBackend.monkeyMux,
                scopeWorkingDirectory: '/explicit',
                liveWindows: windows,
                isProUser: true,
                startClisInYoloMode: yolo,
                preferredTool: tool,
                activeNativeAcpSessionKey: activeNativeAcpSessionKey,
                acpSessionManager: acpSessionManager,
                inBar: inBar,
                loadModePreference: () async => mode,
                onAction: onAction ?? (_) {},
                headerBuilder: (context, toggle, {required expanded}) =>
                    TextButton(onPressed: toggle, child: const Text('History')),
              ),
            ),
          ),
        ),
      );
      for (final inBar in [false, true]) {
        testWidgets(
          'All agents resumes a different agent with the same id as the '
          'current chat inBar=$inBar',
          (tester) async {
            final current = fakeAcpKey(
              hostId: session.hostId,
              providerId: AcpBuiltinProviderIds.codex,
              acpSessionId: 'shared',
            );
            final manager =
                FakeAcpSessionManager(
                    sessions: [
                      fakeAcpSession(
                        key: current,
                        cwd: '/explicit',
                        title: 'Current work',
                        capabilities: const AcpAgentCapabilities(
                          session: AcpSessionCapabilities(
                            list: true,
                            archive: true,
                          ),
                        ),
                      ),
                    ],
                  )
                  ..storedSessions = const [
                    AcpSessionInfo(
                      sessionId: 'shared',
                      cwd: '/explicit',
                      title: 'Current work',
                    ),
                    AcpSessionInfo(
                      sessionId: 'old',
                      cwd: '/explicit',
                      title: 'Older work',
                      archived: true,
                    ),
                  ];
            addTearDown(manager.dispose);
            when(
              () => discovery.discoverSessionsStream(
                session,
                workingDirectory: '/explicit',
                maxPerTool: any(named: 'maxPerTool'),
                toolName: any(named: 'toolName'),
                tools: any(named: 'tools'),
              ),
            ).thenAnswer(
              (invocation) => Stream.value(
                DiscoveredSessionsResult(
                  sessions:
                      invocation.namedArguments[#toolName] == 'Claude Code'
                      ? const [
                          ToolSessionInfo(
                            toolName: 'Claude Code',
                            sessionId: 'shared',
                            summary: 'Other work',
                            workingDirectory: '/explicit',
                          ),
                        ]
                      : const [],
                ),
              ),
            );
            TmuxNavigatorAction? action;
            await tester.pumpWidget(
              recentHost(
                inBar: inBar,
                windows: const [],
                activeNativeAcpSessionKey: current,
                acpSessionManager: manager,
                mode: AgentWindowModePreference.preferNative,
                onAction: (value) => action = value,
              ),
            );
            await tester.pumpAndSettle();
            await tester.tap(find.text('History'));
            await tester.pumpAndSettle();
            await tester.tap(find.text('All agents'));
            await tester.pumpAndSettle();

            expect(find.text('current'), findsOneWidget);
            expect(find.text('Other work'), findsOneWidget);
            expect(find.text('Older work'), findsNothing);
            await tester.tap(find.text('Current work'));
            await tester.pumpAndSettle();
            expect(action, isNull);
            await tester.tap(find.text('Archived'));
            await tester.pumpAndSettle();
            expect(find.text('Other work'), findsNothing);
            expect(find.text('Older work'), findsOneWidget);

            await tester.tap(find.widgetWithText(ChoiceChip, 'Claude Code'));
            await tester.pumpAndSettle();
            expect(find.text('Archived'), findsNothing);
            expect(find.text('Older work'), findsNothing);
            await tester.tap(find.widgetWithText(ChoiceChip, 'All agents'));
            await tester.pumpAndSettle();
            expect(find.text('Current work'), findsOneWidget);
            await tester.tap(find.text('Other work'));
            await tester.pumpAndSettle();
            final resumed = action! as TmuxResumeAcpSessionAction;
            expect(resumed.providerId, AcpBuiltinProviderIds.claudeAgent);
            expect(resumed.acpSessionId, 'shared');
          },
        );

        for (final (mode, forcePicker) in [
          (AgentWindowModePreference.preferNative, false),
          (AgentWindowModePreference.preferTerminal, false),
          (AgentWindowModePreference.preferNative, true),
          (AgentWindowModePreference.preferTerminal, true),
        ]) {
          testWidgets(
            'live-only history resumes with $mode forcePicker=$forcePicker inBar=$inBar',
            (tester) async {
              const liveWindow = TmuxWindow(
                index: 1,
                name: 'codex',
                isActive: true,
                currentPath: '/explicit',
                agentTool: AgentLaunchTool.codex,
                activeAgentSessionId: 'live-session',
                activeAgentSessionConfidence: AgentSessionConfidence.high,
                agentSessionTitle: 'Live-only work',
              );
              const info = ToolSessionInfo(
                toolName: 'Codex',
                sessionId: 'live-session',
                workingDirectory: '/explicit',
                summary: 'Live-only work',
              );
              when(
                () => discovery.discoverSessionsStream(
                  session,
                  workingDirectory: '/explicit',
                  maxPerTool: any(named: 'maxPerTool'),
                  toolName: any(named: 'toolName'),
                  tools: any(named: 'tools'),
                ),
              ).thenAnswer(
                (_) =>
                    Stream.value(DiscoveredSessionsResult(sessions: const [])),
              );
              when(
                () => discovery.buildResumeCommand(info, startInYoloMode: true),
              ).thenReturn('codex --yolo resume live-session');
              TmuxNavigatorAction? action;
              await tester.pumpWidget(
                recentHost(
                  inBar: inBar,
                  windows: const [liveWindow],
                  mode: mode,
                  yolo: true,
                  tool: AgentLaunchTool.codex,
                  onAction: (value) => action = value,
                ),
              );
              await tester.pumpAndSettle();
              verifyNever(
                () => discovery.discoverSessionsStream(
                  session,
                  workingDirectory: '/explicit',
                  maxPerTool: any(named: 'maxPerTool'),
                  toolName: any(named: 'toolName'),
                  tools: any(named: 'tools'),
                ),
              );
              await tester.tap(find.text('History'));
              await tester.pumpAndSettle();
              await tester.tap(find.text('Codex'));
              await tester.pumpAndSettle();
              final expectedNative =
                  (mode == AgentWindowModePreference.preferNative) !=
                  forcePicker;
              if (forcePicker) {
                await tester.longPress(find.text('Live-only work'));
                await tester.pumpAndSettle();
                await tester.tap(
                  find.text(expectedNative ? 'Native chat' : 'Terminal'),
                );
              } else {
                await tester.tap(find.text('Live-only work'));
              }
              await tester.pumpAndSettle();
              if (expectedNative) {
                expect(action, isA<TmuxResumeAcpSessionAction>());
                final native = action! as TmuxResumeAcpSessionAction;
                expect(native.providerId, AcpBuiltinProviderIds.codex);
                expect(native.acpSessionId, 'live-session');
                expect(native.workingDirectory, '/explicit');
              } else {
                expect(action, isA<TmuxResumeSessionAction>());
                final terminal = action! as TmuxResumeSessionAction;
                expect(
                  terminal.resumeCommand,
                  'codex --yolo resume live-session',
                );
                expect(terminal.workingDirectory, '/explicit');
              }
            },
          );
        }

        testWidgets(
          'forwards windows flag to buildResumeCommand on Windows hosts inBar=$inBar',
          (tester) async {
            final winClient = MockSshClient();
            when(() => winClient.remoteVersion)
                .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
            session = SshSession(
              connectionId: 2,
              hostId: 1,
              client: winClient,
              config: const SshConnectionConfig(
                hostname: 'example.com',
                port: 22,
                username: 'demo',
              ),
            );
            when(() => defaultTmux.detectInstalledAgentTools(session))
                .thenAnswer(
                  (_) async => const <AgentLaunchTool>{AgentLaunchTool.codex},
                );
            const liveWindow = TmuxWindow(
              index: 1,
              name: 'codex',
              isActive: true,
              currentPath: r'C:\Users\demo\project',
              agentTool: AgentLaunchTool.codex,
              activeAgentSessionId: 'win-live-session',
              activeAgentSessionConfidence: AgentSessionConfidence.high,
              agentSessionTitle: 'Windows live work',
            );
            const info = ToolSessionInfo(
              toolName: 'Codex',
              sessionId: 'win-live-session',
              workingDirectory: r'C:\Users\demo\project',
              summary: 'Windows live work',
            );
            when(
              () => discovery.discoverSessionsStream(
                session,
                workingDirectory: '/explicit',
                maxPerTool: any(named: 'maxPerTool'),
                toolName: any(named: 'toolName'),
                tools: any(named: 'tools'),
              ),
            ).thenAnswer(
              (_) => Stream.value(DiscoveredSessionsResult(sessions: const [])),
            );
            when(
              () => discovery.buildResumeCommand(
                info,
                startInYoloMode: true,
                windows: true,
              ),
            ).thenReturn('codex --yolo resume "win-live-session"');
            TmuxNavigatorAction? action;
            await tester.pumpWidget(
              recentHost(
                inBar: inBar,
                windows: const [liveWindow],
                yolo: true,
                tool: AgentLaunchTool.codex,
                onAction: (value) => action = value,
              ),
            );
            await tester.pumpAndSettle();

            await tester.tap(find.text('History'));
            await tester.pumpAndSettle();
            await tester.tap(find.text('Codex'));
            await tester.pumpAndSettle();
            await tester.tap(find.text('Windows live work'));
            await tester.pumpAndSettle();

            verify(
              () => discovery.buildResumeCommand(
                info,
                startInYoloMode: true,
                windows: true,
              ),
            ).called(1);
            expect(action, isA<TmuxResumeSessionAction>());
            final terminal = action! as TmuxResumeSessionAction;
            expect(
              terminal.resumeCommand,
              'codex --yolo resume "win-live-session"',
            );
            expect(terminal.workingDirectory, r'C:\Users\demo\project');
          },
        );

        testWidgets(
          'resolves secondary executables before rendering resume commands inBar=$inBar',
          (tester) async {
            final winClient = MockSshClient();
            when(() => winClient.remoteVersion)
                .thenReturn('SSH-2.0-OpenSSH_for_Windows_9.5');
            session = SshSession(
              connectionId: 22,
              hostId: 1,
              client: winClient,
              config: const SshConnectionConfig(
                hostname: 'example.com',
                port: 22,
                username: 'demo',
              ),
            );
            final tmux = _MockTmuxService();
            when(() => tmux.detectInstalledAgentTools(session)).thenAnswer(
              (_) async => const <AgentLaunchTool>{AgentLaunchTool.openCode},
            );
            when(
              () => tmux.resolveAgentToolExecutable(
                session,
                AgentLaunchTool.openCode,
              ),
            ).thenAnswer((_) async => 'opencode2');
            const openCodeSession = ToolSessionInfo(
              toolName: 'OpenCode',
              sessionId: 'ses_win_oc2',
              workingDirectory: r'C:\Users\demo\project',
              summary: 'Windows OpenCode 2 session',
            );
            final realDiscovery = AgentSessionDiscoveryService();
            when(
              () => discovery.discoverSessionsStream(
                session,
                workingDirectory: '/explicit',
                maxPerTool: any(named: 'maxPerTool'),
                toolName: any(named: 'toolName'),
                tools: any(named: 'tools'),
              ),
            ).thenAnswer(
              (invocation) => Stream.value(
                DiscoveredSessionsResult(
                  sessions: invocation.namedArguments[#toolName] == 'OpenCode'
                      ? const [openCodeSession]
                      : const [],
                  attemptedTools: const ['OpenCode'],
                ),
              ),
            );
            when(
              () => discovery.buildResumeCommand(
                openCodeSession,
                startInYoloMode: true,
                windows: true,
                executable: 'opencode2',
              ),
            ).thenAnswer(
              (_) => realDiscovery.buildResumeCommand(
                openCodeSession,
                startInYoloMode: true,
                windows: true,
                executable: 'opencode2',
              ),
            );

            TmuxNavigatorAction? action;
            await tester.pumpWidget(
              recentHost(
                inBar: inBar,
                windows: const [],
                yolo: true,
                tool: AgentLaunchTool.openCode,
                tmuxService: tmux,
                onAction: (value) => action = value,
              ),
            );
            await tester.pumpAndSettle();

            await tester.tap(find.text('History'));
            await tester.pumpAndSettle();
            await tester.tap(find.text('OpenCode'));
            await tester.pumpAndSettle();
            await tester.tap(find.text('Windows OpenCode 2 session'));
            await tester.pumpAndSettle();

            expect(action, isA<TmuxResumeSessionAction>());
            final resumed = action! as TmuxResumeSessionAction;
            expect(resumed.agentTool, AgentLaunchTool.openCode);
            expect(
              decodeEncodedPowerShell(resumed.resumeCommand),
              r"""$env:OPENCODE_PERMISSION='{"*":"allow"}'; & 'opencode2' --auto --session 'ses_win_oc2'""",
            );
          },
        );

        testWidgets(
          'explicit scope retains discovery across live-window changes inBar=$inBar',
          (tester) async {
            var loads = 0;
            when(
              () => discovery.discoverSessionsStream(
                session,
                workingDirectory: '/explicit',
                maxPerTool: any(named: 'maxPerTool'),
                tools: any(named: 'tools'),
              ),
            ).thenAnswer((_) {
              loads++;
              return Stream.value(DiscoveredSessionsResult(sessions: const []));
            });
            var path = '/one';
            late StateSetter rebuild;
            await tester.pumpWidget(
              StatefulBuilder(
                builder: (context, setState) {
                  rebuild = setState;
                  return recentHost(
                    inBar: inBar,
                    windows: [
                      TmuxWindow(
                        index: 1,
                        name: 'shell',
                        isActive: true,
                        currentPath: path,
                      ),
                    ],
                  );
                },
              ),
            );
            await tester.pumpAndSettle();
            expect(loads, 0);
            await tester.tap(find.text('History'));
            await tester.pumpAndSettle();
            expect(loads, 1);
            rebuild(() => path = '/two');
            await tester.pumpAndSettle();
            expect(loads, 1);
            await tester.tap(find.text('History'));
            await tester.pumpAndSettle();
            await tester.tap(find.text('History'));
            await tester.pumpAndSettle();
            expect(loads, 1);
          },
        );

        testWidgets(
          'hidden agents stay out of live and detected history until unhidden inBar=$inBar',
          (tester) async {
            await SettingsService(db).setJson(SettingKeys.hiddenAgentTools, {
              '${session.hostId}': ['codex'],
            });
            final probes = <List<AgentLaunchTool>>[];
            when(
              () => discovery.discoverSessionsStream(
                session,
                workingDirectory: '/explicit',
                maxPerTool: any(named: 'maxPerTool'),
                tools: any(named: 'tools'),
              ),
            ).thenAnswer((invocation) {
              probes.add(
                (invocation.namedArguments[#tools] as Iterable<AgentLaunchTool>)
                    .toList(),
              );
              return Stream.value(DiscoveredSessionsResult(sessions: const []));
            });
            await tester.pumpWidget(
              recentHost(
                inBar: inBar,
                tool: AgentLaunchTool.codex,
                windows: const [
                  TmuxWindow(
                    index: 1,
                    name: 'work',
                    isActive: true,
                    agentTool: AgentLaunchTool.codex,
                    activeAgentSessionId: 'live-session',
                    activeAgentSessionConfidence: AgentSessionConfidence.high,
                  ),
                ],
              ),
            );
            await tester.tap(find.text('History'));
            await tester.pumpAndSettle();
            expect(probes.single, [AgentLaunchTool.claudeCode]);
            expect(find.text('Codex'), findsNothing);
            final container = ProviderScope.containerOf(
              tester.element(find.text('History')),
            );
            final visibility = container.read(
              hiddenAgentToolsProvider(session.hostId).notifier,
            );
            await visibility.setHidden(
              AgentLaunchTool.claudeCode,
              hidden: true,
            );
            await tester.pumpAndSettle();
            expect(
              find.textContaining('All resumable agents are hidden'),
              findsOneWidget,
            );
            await visibility.setHidden(AgentLaunchTool.codex, hidden: false);
            await tester.pumpAndSettle();
            expect(find.text('Codex'), findsOneWidget);
            expect(probes.last, [AgentLaunchTool.codex]);
          },
        );

        testWidgets(
          'shows only installed resumable agents and probes only them inBar=$inBar',
          (tester) async {
            final tmux = _MockTmuxService();
            when(() => tmux.detectInstalledAgentTools(session)).thenAnswer(
              (_) async => const <AgentLaunchTool>{
                AgentLaunchTool.claudeCode,
                AgentLaunchTool.openclaw,
              },
            );
            Iterable<AgentLaunchTool>? probedTools;
            when(
              () => discovery.discoverSessionsStream(
                session,
                workingDirectory: '/explicit',
                maxPerTool: any(named: 'maxPerTool'),
                tools: any(named: 'tools'),
              ),
            ).thenAnswer((invocation) {
              probedTools =
                  invocation.namedArguments[#tools]
                      as Iterable<AgentLaunchTool>?;
              return Stream.value(
                DiscoveredSessionsResult(
                  sessions: const <ToolSessionInfo>[
                    ToolSessionInfo(
                      toolName: 'Claude Code',
                      sessionId: 'claude-1',
                      summary: 'Installed Claude work',
                    ),
                    ToolSessionInfo(
                      toolName: 'Codex',
                      sessionId: 'codex-uninstalled',
                      summary: 'Stale uninstalled session',
                    ),
                  ],
                  attemptedTools: const <String>['Claude Code', 'Codex'],
                ),
              );
            });

            await tester.pumpWidget(
              recentHost(
                inBar: inBar,
                windows: const <TmuxWindow>[],
                tmuxService: tmux,
              ),
            );
            await tester.pumpAndSettle();

            verifyNever(() => tmux.detectInstalledAgentTools(session));
            await tester.tap(find.text('History'));
            await tester.pumpAndSettle();

            expect(probedTools, [AgentLaunchTool.claudeCode]);
            expect(find.text('Claude Code'), findsOneWidget);
            expect(find.text('Codex'), findsNothing);
            expect(find.text('Copilot CLI'), findsNothing);
            expect(find.text('Cursor Agent'), findsNothing);
            expect(find.text('OpenClaw'), findsNothing);
          },
        );

        testWidgets(
          'waits for installed-tool detection and shows empty state when none are resumable inBar=$inBar',
          (tester) async {
            final completer = Completer<Set<AgentLaunchTool>>();
            final tmux = _MockTmuxService();
            when(() => tmux.detectInstalledAgentTools(session))
                .thenAnswer((_) => completer.future);

            await tester.pumpWidget(
              recentHost(
                inBar: inBar,
                windows: const <TmuxWindow>[],
                tmuxService: tmux,
              ),
            );
            await tester.pumpAndSettle();

            await tester.tap(find.text('History'));
            await tester.pump();

            expect(find.text('Detecting installed CLIs…'), findsOneWidget);
            verifyNever(
              () => discovery.discoverSessionsStream(
                session,
                workingDirectory: any(named: 'workingDirectory'),
                maxPerTool: any(named: 'maxPerTool'),
                toolName: any(named: 'toolName'),
                tools: any(named: 'tools'),
              ),
            );

            completer.complete(const <AgentLaunchTool>{
              AgentLaunchTool.openclaw,
            });
            await tester.pumpAndSettle();

            expect(
              find.text('No installed agents with resumable sessions.'),
              findsOneWidget,
            );
            verifyNever(
              () => discovery.discoverSessionsStream(
                session,
                workingDirectory: any(named: 'workingDirectory'),
                maxPerTool: any(named: 'maxPerTool'),
                toolName: any(named: 'toolName'),
                tools: any(named: 'tools'),
              ),
            );
          },
        );

        testWidgets(
          'retries installed-tool detection after failure, refreshes without invalidating cache, and updates via listenable inBar=$inBar',
          (tester) async {
            var refreshAttempt = 0;
            final tmux = _MockTmuxService();
            final toolsNotifier = ValueNotifier<Set<AgentLaunchTool>?>(null);
            addTearDown(toolsNotifier.dispose);
            when(() => tmux.installedAgentToolsListenable(session.connectionId))
                .thenReturn(toolsNotifier);
            when(() => tmux.detectInstalledAgentTools(session))
                .thenAnswer((_) async => throw StateError('probe failed'));
            when(() => tmux.refreshInstalledAgentTools(session))
                .thenAnswer((_) async {
                  refreshAttempt++;
                  if (refreshAttempt == 1) {
                    return const <AgentLaunchTool>{};
                  }
                  if (refreshAttempt == 2) {
                    throw StateError('refresh failed after empty');
                  }
                  if (refreshAttempt == 3) {
                    return const <AgentLaunchTool>{AgentLaunchTool.claudeCode};
                  }
                  return const <AgentLaunchTool>{
                    AgentLaunchTool.claudeCode,
                    AgentLaunchTool.pi,
                  };
                });
            when(
              () => discovery.discoverSessionsStream(
                session,
                workingDirectory: '/explicit',
                maxPerTool: any(named: 'maxPerTool'),
                tools: any(named: 'tools'),
              ),
            ).thenAnswer(
              (_) => Stream.value(DiscoveredSessionsResult(sessions: const [])),
            );

            await tester.pumpWidget(
              recentHost(
                inBar: inBar,
                windows: const <TmuxWindow>[],
                tmuxService: tmux,
              ),
            );
            await tester.pumpAndSettle();

            // Initial expand fails -> retry row shown.
            await tester.tap(find.text('History'));
            await tester.pumpAndSettle();
            expect(
              find.text('Could not detect installed CLIs'),
              findsOneWidget,
            );
            expect(find.text('Tap to retry'), findsOneWidget);

            // Retry returns empty -> tappable empty state shown.
            await tester.tap(find.text('Could not detect installed CLIs'));
            await tester.pumpAndSettle();
            expect(
              find.text('No installed agents with resumable sessions.'),
              findsOneWidget,
            );
            expect(find.text('Tap to refresh'), findsOneWidget);

            // Refresh after empty fails -> retry row surfaces instead of hiding behind empty state.
            await tester.tap(
              find.text('No installed agents with resumable sessions.'),
            );
            await tester.pumpAndSettle();
            expect(
              find.text('Could not detect installed CLIs'),
              findsOneWidget,
            );

            // Next retry succeeds with Claude Code.
            await tester.tap(find.text('Could not detect installed CLIs'));
            await tester.pumpAndSettle();
            expect(find.text('Claude Code'), findsOneWidget);
            expect(find.text('Pi'), findsNothing);

            // Background update via listenable updates an already-expanded section live.
            toolsNotifier.value = const <AgentLaunchTool>{
              AgentLaunchTool.claudeCode,
              AgentLaunchTool.codex,
            };
            await tester.pumpAndSettle();
            expect(find.text('Claude Code'), findsOneWidget);
            expect(find.text('Codex'), findsOneWidget);

            // Collapse and re-expand refreshes without wiping the shared cache.
            await tester.tap(find.text('History'));
            await tester.pumpAndSettle();
            await tester.tap(find.text('History'));
            await tester.pumpAndSettle();
            expect(find.text('Claude Code'), findsOneWidget);
            expect(find.text('Pi'), findsOneWidget);
            verifyNever(
              () => tmux.invalidateInstalledAgentTools(session.connectionId),
            );
          },
        );

        testWidgets(
          'retains live MonkeyMux resumable window and offers retry when tool detection fails inBar=$inBar',
          (tester) async {
            final tmux = _MockTmuxService();
            when(() => tmux.detectInstalledAgentTools(session))
                .thenAnswer((_) async => throw StateError('probe failed'));
            when(() => tmux.refreshInstalledAgentTools(session)).thenAnswer(
              (_) async => const <AgentLaunchTool>{
                AgentLaunchTool.claudeCode,
                AgentLaunchTool.pi,
              },
            );
            when(
              () => discovery.discoverSessionsStream(
                session,
                workingDirectory: '/explicit',
                maxPerTool: any(named: 'maxPerTool'),
                tools: any(named: 'tools'),
              ),
            ).thenAnswer(
              (_) => Stream.value(DiscoveredSessionsResult(sessions: const [])),
            );
            const liveWindow = TmuxWindow(
              index: 1,
              name: 'pi',
              isActive: true,
              currentPath: '/explicit',
              agentTool: AgentLaunchTool.pi,
              activeAgentSessionId: 'pi-live-1',
              activeAgentSessionConfidence: AgentSessionConfidence.high,
              agentSessionTitle: 'Live Pi work',
            );

            await tester.pumpWidget(
              recentHost(
                inBar: inBar,
                windows: const [liveWindow],
                tmuxService: tmux,
              ),
            );
            await tester.pumpAndSettle();

            await tester.tap(find.text('History'));
            await tester.pumpAndSettle();

            expect(find.text('Pi'), findsOneWidget);
            expect(
              find.text('Could not detect other installed CLIs'),
              findsOneWidget,
            );

            await tester.tap(
              find.text('Could not detect other installed CLIs'),
            );
            await tester.pumpAndSettle();
            expect(find.text('Claude Code'), findsOneWidget);
            expect(find.text('Pi'), findsOneWidget);
            expect(
              find.text('Could not detect other installed CLIs'),
              findsNothing,
            );
          },
        );

        testWidgets(
          'uses live ACP listing, archive controls, status, and unarchiveFirst '
          'even when a terminal window is focused inBar=$inBar',
          (tester) async {
            final acpKey = fakeAcpKey(
              hostId: session.hostId,
              providerId: AcpBuiltinProviderIds.codex,
              bridgeId: 'bridge-codex',
              acpSessionId: 'ses-live-acp',
            );
            final liveAcp = fakeAcpSession(
              key: acpKey,
              cwd: '/explicit',
              title: 'Live Codex chat',
              capabilities: const AcpAgentCapabilities(
                session: AcpSessionCapabilities(
                  list: true,
                  archive: true,
                  status: true,
                ),
              ),
            );
            final acpManager = FakeAcpSessionManager(sessions: [liveAcp])
              ..storedSessions = const [
                AcpSessionInfo(
                  sessionId: 'ses-open',
                  cwd: '/explicit',
                  title: 'Open ACP session',
                  archived: false,
                ),
                AcpSessionInfo(
                  sessionId: 'ses-archived',
                  cwd: '/explicit',
                  title: 'Archived ACP session',
                  archived: true,
                ),
              ]
              ..sessionStatuses = {'ses-open': AcpSessionStatus.open};
            addTearDown(acpManager.dispose);

            when(
              () => discovery.discoverSessionsStream(
                session,
                workingDirectory: '/explicit',
                maxPerTool: any(named: 'maxPerTool'),
                toolName: any(named: 'toolName'),
                tools: any(named: 'tools'),
              ),
            ).thenAnswer(
              (_) => Stream.value(DiscoveredSessionsResult(sessions: const [])),
            );

            TmuxNavigatorAction? action;
            await tester.pumpWidget(
              recentHost(
                inBar: inBar,
                windows: const [
                  TmuxWindow(
                    index: 0,
                    name: 'zsh',
                    isActive: true,
                    currentPath: '/explicit',
                  ),
                ],
                mode: AgentWindowModePreference.preferNative,
                tool: AgentLaunchTool.codex,
                acpSessionManager: acpManager,
                onAction: (value) => action = value,
              ),
            );
            await tester.pumpAndSettle();

            await tester.tap(find.text('History'));
            await tester.pumpAndSettle();
            await tester.tap(find.text('Codex'));
            await tester.pumpAndSettle();

            expect(
              find.byKey(
                const ValueKey<String>('ai-session-picker-archive-filter'),
              ),
              findsOneWidget,
            );
            expect(find.text('Open ACP session'), findsOneWidget);
            expect(
              acpManager.sessionStatusQueries,
              contains(('bridge-codex', 'ses-open')),
            );

            await tester.tap(
              find.byKey(
                const ValueKey<String>('ai-session-archive-action-ses-open'),
              ),
            );
            await tester.pumpAndSettle();
            expect(acpManager.archivedRemote, [(acpKey.value, 'ses-open')]);

            await tester.tap(
              find.descendant(
                of: find.byKey(
                  const ValueKey<String>('ai-session-picker-archive-filter'),
                ),
                matching: find.text('Archived'),
              ),
            );
            await tester.pumpAndSettle();
            expect(
              acpManager.storedSessionArchiveFilters.last,
              AcpSessionArchiveFilter.only,
            );
            expect(find.text('Live Codex chat'), findsNothing);
            await tester.tap(find.text('Archived ACP session'));
            await tester.pumpAndSettle();

            expect(action, isA<TmuxResumeAcpSessionAction>());
            final resumed = action! as TmuxResumeAcpSessionAction;
            expect(resumed.providerId, AcpBuiltinProviderIds.codex);
            expect(resumed.acpSessionId, 'ses-archived');
            expect(resumed.unarchiveFirst, isTrue);
          },
        );

        testWidgets(
          'marks the focused native session as current and unarchives before '
          'terminal resume inBar=$inBar',
          (tester) async {
            final acpKey = fakeAcpKey(
              hostId: session.hostId,
              providerId: AcpBuiltinProviderIds.codex,
              bridgeId: 'bridge-codex',
              acpSessionId: 'ses-current',
            );
            final liveAcp = fakeAcpSession(
              key: acpKey,
              cwd: '/explicit',
              title: 'Current Codex chat',
              capabilities: const AcpAgentCapabilities(
                session: AcpSessionCapabilities(
                  list: true,
                  archive: true,
                  status: true,
                ),
              ),
            );
            final acpManager = FakeAcpSessionManager(sessions: [liveAcp])
              ..storedSessions = const [
                AcpSessionInfo(
                  sessionId: 'ses-current',
                  cwd: '/explicit',
                  title: 'Current Codex chat',
                  archived: false,
                ),
                AcpSessionInfo(
                  sessionId: 'ses-old-archived',
                  cwd: '/explicit',
                  title: 'Old archived work',
                  archived: true,
                ),
              ];
            addTearDown(acpManager.dispose);

            when(
              () => discovery.discoverSessionsStream(
                session,
                workingDirectory: '/explicit',
                maxPerTool: any(named: 'maxPerTool'),
                toolName: any(named: 'toolName'),
                tools: any(named: 'tools'),
              ),
            ).thenAnswer(
              (_) => Stream.value(DiscoveredSessionsResult(sessions: const [])),
            );
            const archivedInfo = ToolSessionInfo(
              toolName: 'Codex',
              sessionId: 'ses-old-archived',
              workingDirectory: '/explicit',
              summary: 'Old archived work',
              archived: true,
            );
            when(
              () => discovery.buildResumeCommand(
                archivedInfo,
                startInYoloMode: any(named: 'startInYoloMode'),
                windows: any(named: 'windows'),
                executable: any(named: 'executable'),
              ),
            ).thenReturn('codex resume ses-old-archived');

            TmuxNavigatorAction? action;
            await tester.pumpWidget(
              recentHost(
                inBar: inBar,
                windows: const [],
                tool: AgentLaunchTool.codex,
                activeNativeAcpSessionKey: acpKey,
                acpSessionManager: acpManager,
                onAction: (value) => action = value,
              ),
            );
            await tester.pumpAndSettle();

            await tester.tap(find.text('History'));
            await tester.pumpAndSettle();
            await tester.tap(find.text('Codex'));
            await tester.pumpAndSettle();

            expect(find.text('current'), findsOneWidget);
            await tester.tap(find.text('Current Codex chat'));
            await tester.pumpAndSettle();
            expect(action, isNull);

            await tester.tap(
              find.descendant(
                of: find.byKey(
                  const ValueKey<String>('ai-session-picker-archive-filter'),
                ),
                matching: find.text('Archived'),
              ),
            );
            await tester.pumpAndSettle();
            await tester.tap(find.text('Old archived work'));
            await tester.pumpAndSettle();

            expect(acpManager.unarchivedRemote, [
              (acpKey.value, 'ses-old-archived'),
            ]);
            expect(action, isA<TmuxResumeSessionAction>());
            expect(
              (action! as TmuxResumeSessionAction).resumeCommand,
              'codex resume ses-old-archived',
            );
          },
        );

        testWidgets(
          'protects backing session from archiving, keeps archived terminal '
          'sessions out of Active, scopes live ACP rows to the backing bridge, '
          'and aborts terminal resume on unarchive error inBar=$inBar',
          (tester) async {
            final backingKey = fakeAcpKey(
              hostId: session.hostId,
              providerId: AcpBuiltinProviderIds.codex,
              bridgeId: 'bridge-primary',
              acpSessionId: 'ses-backing',
            );
            final otherBridgeKey = fakeAcpKey(
              hostId: session.hostId,
              providerId: AcpBuiltinProviderIds.codex,
              bridgeId: 'bridge-other',
              acpSessionId: 'ses-other-profile',
            );
            final backingSession = fakeAcpSession(
              key: backingKey,
              cwd: '/explicit',
              title: 'Backing Codex chat',
              capabilities: const AcpAgentCapabilities(
                session: AcpSessionCapabilities(
                  list: true,
                  archive: true,
                  status: true,
                ),
              ),
              lastActivityAt: DateTime.utc(2026, 12, 11, 12),
            );
            final otherBridgeSession = fakeAcpSession(
              key: otherBridgeKey,
              cwd: '/explicit',
              title: 'Other profile chat',
              lastActivityAt: DateTime.utc(2026, 12, 11, 10),
            );
            final acpManager =
                FakeAcpSessionManager(
                    sessions: [backingSession, otherBridgeSession],
                  )
                  ..storedSessions = const [
                    AcpSessionInfo(
                      sessionId: 'ses-backing',
                      cwd: '/explicit',
                      title: 'Backing Codex chat',
                      archived: false,
                    ),
                    AcpSessionInfo(
                      sessionId: 'ses-term-live',
                      cwd: '/explicit',
                      title: 'Terminal Codex work',
                      archived: false,
                    ),
                    AcpSessionInfo(
                      sessionId: 'ses-archived-fail',
                      cwd: '/explicit',
                      title: 'Broken archived work',
                      archived: true,
                    ),
                  ]
                  ..unarchiveRemoteError = const AcpSessionError(
                    kind: AcpSessionErrorKind.protocol,
                    message: 'Could not unarchive session.',
                  );
            addTearDown(acpManager.dispose);

            when(
              () => discovery.discoverSessionsStream(
                session,
                workingDirectory: '/explicit',
                maxPerTool: any(named: 'maxPerTool'),
                toolName: any(named: 'toolName'),
                tools: any(named: 'tools'),
              ),
            ).thenAnswer(
              (_) => Stream.value(DiscoveredSessionsResult(sessions: const [])),
            );

            TmuxNavigatorAction? action;
            await tester.pumpWidget(
              recentHost(
                inBar: inBar,
                windows: const [
                  TmuxWindow(
                    index: 0,
                    name: 'codex',
                    isActive: true,
                    currentPath: '/explicit',
                    agentTool: AgentLaunchTool.codex,
                    activeAgentSessionId: 'ses-term-live',
                    activeAgentSessionConfidence: AgentSessionConfidence.high,
                    agentSessionTitle: 'Terminal Codex work',
                  ),
                ],
                tool: AgentLaunchTool.codex,
                acpSessionManager: acpManager,
                onAction: (value) => action = value,
              ),
            );
            await tester.pumpAndSettle();

            await tester.tap(find.text('History'));
            await tester.pumpAndSettle();
            await tester.tap(find.text('Codex'));
            await tester.pumpAndSettle();

            // Backing session hides its archive button, and the unrelated
            // bridge's session is not merged into this bridge's picker.
            expect(
              find.byKey(
                const ValueKey<String>('ai-session-archive-action-ses-backing'),
              ),
              findsNothing,
            );
            expect(find.text('Other profile chat'), findsNothing);

            // Archiving a session whose terminal window stays open removes it
            // from the Active list and keeps it out after refresh.
            acpManager.storedSessions = const [
              AcpSessionInfo(
                sessionId: 'ses-backing',
                cwd: '/explicit',
                title: 'Backing Codex chat',
                archived: false,
              ),
              AcpSessionInfo(
                sessionId: 'ses-archived-fail',
                cwd: '/explicit',
                title: 'Broken archived work',
                archived: true,
              ),
            ];
            await tester.tap(
              find.byKey(
                const ValueKey<String>(
                  'ai-session-archive-action-ses-term-live',
                ),
              ),
            );
            await tester.pumpAndSettle();
            expect(find.text('Terminal Codex work'), findsNothing);

            // Picking an archived session when unarchive fails shows the error
            // and aborts terminal resume.
            await tester.tap(
              find.descendant(
                of: find.byKey(
                  const ValueKey<String>('ai-session-picker-archive-filter'),
                ),
                matching: find.text('Archived'),
              ),
            );
            await tester.pumpAndSettle();
            await tester.tap(find.text('Broken archived work'));
            await tester.pumpAndSettle();

            expect(find.text('Could not unarchive session.'), findsOneWidget);
            expect(action, isNull);
          },
        );

        testWidgets(
          'keeps archived terminal sessions out of a reopened Active picker '
          'and preserves the listing profile on terminal resume inBar=$inBar',
          (tester) async {
            final hermesKey = fakeAcpKey(
              hostId: session.hostId,
              providerId: AcpBuiltinProviderIds.hermes,
              bridgeId: 'bridge-hermes-work',
              acpSessionId: 'ses-hermes-backing',
            );
            final hermesSession = fakeAcpSession(
              key: hermesKey,
              providerLabel: 'Hermes · work',
              cwd: '/explicit',
              title: 'Backing Hermes work chat',
              capabilities: const AcpAgentCapabilities(
                session: AcpSessionCapabilities(
                  list: true,
                  archive: true,
                  status: true,
                ),
              ),
              lastActivityAt: DateTime.utc(2026, 12, 11, 12),
            );
            final acpManager = FakeAcpSessionManager(sessions: [hermesSession])
              // Agent's Active list omits the still-open archived terminal row.
              ..storedSessions = const [
                AcpSessionInfo(
                  sessionId: 'ses-hermes-active',
                  cwd: '/explicit',
                  title: 'Active Hermes work task',
                  archived: false,
                ),
              ];
            addTearDown(acpManager.dispose);

            when(
              () => discovery.discoverSessionsStream(
                session,
                workingDirectory: '/explicit',
                maxPerTool: any(named: 'maxPerTool'),
                toolName: any(named: 'toolName'),
                tools: any(named: 'tools'),
              ),
            ).thenAnswer(
              (_) => Stream.value(DiscoveredSessionsResult(sessions: const [])),
            );
            const activeHermesInfo = ToolSessionInfo(
              toolName: 'Hermes',
              sessionId: 'ses-hermes-active',
              workingDirectory: '/explicit',
              summary: 'Active Hermes work task',
            );
            when(
              () => discovery.buildResumeCommand(
                activeHermesInfo,
                startInYoloMode: any(named: 'startInYoloMode'),
                launchProfile: 'work',
                windows: any(named: 'windows'),
                executable: any(named: 'executable'),
              ),
            ).thenReturn(
              "hermes --profile 'work' --resume 'ses-hermes-active'",
            );

            TmuxNavigatorAction? action;
            await tester.pumpWidget(
              recentHost(
                inBar: inBar,
                windows: const [
                  TmuxWindow(
                    index: 0,
                    name: 'hermes',
                    isActive: true,
                    currentPath: '/explicit',
                    agentTool: AgentLaunchTool.hermes,
                    activeAgentSessionId: 'ses-archived-still-open',
                    activeAgentSessionConfidence: AgentSessionConfidence.high,
                    agentSessionTitle: 'Archived still-open terminal',
                  ),
                ],
                tool: AgentLaunchTool.hermes,
                acpSessionManager: acpManager,
                onAction: (value) => action = value,
              ),
            );
            await tester.pumpAndSettle();

            await tester.tap(find.text('History'));
            await tester.pumpAndSettle();
            await tester.tap(find.text('Hermes'));
            await tester.pumpAndSettle();

            // Still-open terminal window is NOT re-injected into an
            // authoritative archive-filtered Active listing on reopen.
            expect(find.text('Archived still-open terminal'), findsNothing);
            expect(find.text('Active Hermes work task'), findsOneWidget);

            await tester.tap(find.text('Active Hermes work task'));
            await tester.pumpAndSettle();

            expect(action, isA<TmuxResumeSessionAction>());
            expect(
              (action! as TmuxResumeSessionAction).resumeCommand,
              "hermes --profile 'work' --resume 'ses-hermes-active'",
            );
          },
        );
      }
    });

    group('tmux navigator UI', () {
      late _MockTmuxService tmuxService;
      late _MockAgentLaunchPresetService presetService;
      late _MockAgentSessionDiscoveryService discoveryService;
      late SshSession session;

      Future<void> pumpNavigatorHost(
        WidgetTester tester, {
        required String tmuxSessionName,
        AppDatabase? db,
        RemoteMuxBackend remoteMuxBackend = RemoteMuxBackend.tmux,
        bool startClisInYoloMode = false,
        bool isProUser = true,
        bool? confirmWindowClose,
        ValueChanged<TmuxNavigatorAction?>? onActionSelected,
        FakeAcpSessionManager? acpManager,
        bool fromKeyboardShortcut = false,
        AcpSessionKey? activeNativeAcpSessionKey,
        List<TmuxWindow>? initialWindows,
      }) async {
        final database = db ?? AppDatabase.forTesting(NativeDatabase.memory());
        if (db == null) addTearDown(database.close);
        final resolvedAcpManager = acpManager ?? FakeAcpSessionManager();
        addTearDown(resolvedAcpManager.dispose);
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              databaseProvider.overrideWithValue(database),
              hostAgentFeaturesReaderProvider.overrideWithValue(
                (_) async => const HostAgentFeatures(),
              ),
              if (confirmWindowClose != null)
                confirmMuxWindowCloseNotifierProvider.overrideWith(
                  _TestConfirmMuxWindowCloseNotifier.new,
                ),
              acpSessionManagerProvider.overrideWithValue(resolvedAcpManager),
              acpProvidersProvider.overrideWith(
                (ref) => Stream.value(<AcpProvider>[
                  for (final provider in acpBuiltinProviders) provider,
                ]),
              ),
              tmuxServiceProvider.overrideWithValue(tmuxService),
              agentLaunchPresetServiceProvider.overrideWithValue(presetService),
              agentSessionDiscoveryServiceProvider.overrideWithValue(
                discoveryService,
              ),
            ],
            child: MaterialApp(
              home: Scaffold(
                body: Consumer(
                  builder: (context, ref, _) => TextButton(
                    onPressed: () {
                      Future<TmuxNavigatorAction?> show() => showTmuxNavigator(
                        context: context,
                        session: session,
                        tmuxSessionName: tmuxSessionName,
                        remoteMuxBackend: remoteMuxBackend,
                        remoteMultiplexerService: tmuxService,
                        isProUser: isProUser,
                        startClisInYoloMode: startClisInYoloMode,
                        activeNativeAcpSessionKey: activeNativeAcpSessionKey,
                        initialWindows: initialWindows,
                      );
                      unawaited(
                        (fromKeyboardShortcut
                                ? runHardwareKeyboardFlow(show)
                                : show())
                            .then((action) => onActionSelected?.call(action)),
                      );
                    },
                    child: const Text('Open'),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.pump();
        await tester.pump();
      }

      setUp(() {
        tmuxService = _MockTmuxService();
        presetService = _MockAgentLaunchPresetService();
        discoveryService = _MockAgentSessionDiscoveryService();
        session = _navigatorSession();
        when(() => presetService.getPresetForHost(session.hostId))
            .thenAnswer((_) async => null);
        when(() => tmuxService.watchWindowChanges(session, any()))
            .thenAnswer((_) => const Stream<TmuxWindowChangeEvent>.empty());
      });

      testWidgets('scrolling a selected window keeps its ink below the handle', (
        tester,
      ) async {
        final windows = List.generate(
          20,
          (i) => TmuxWindow(index: i, name: 'Window $i', isActive: i == 0),
        );
        when(() => tmuxService.listWindows(session, 'main'))
            .thenAnswer((_) async => windows);
        when(() => tmuxService.prefetchInstalledAgentTools(session))
            .thenAnswer((_) async {});
        const barKey = ValueKey('bar-paint');
        final database = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(database.close);
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              databaseProvider.overrideWithValue(database),
              tmuxServiceProvider.overrideWithValue(tmuxService),
              localNotificationServiceProvider.overrideWithValue(
                _RecordingNotifications(),
              ),
              hostNotificationPrefsProvider.overrideWith(
                (ref, hostId) => Stream.value(const HostNotificationPrefs()),
              ),
              agentLaunchPresetServiceProvider.overrideWithValue(presetService),
            ],
            child: MaterialApp(
              home: Scaffold(
                body: RepaintBoundary(
                  key: barKey,
                  child: Consumer(
                    builder: (context, ref, _) =>
                        buildTmuxExpandableBarTestHost(
                          ref: ref,
                          session: session,
                          remoteMultiplexerService: tmuxService,
                        ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final bar = find.byKey(barKey);
        final viewport = find.byKey(const ValueKey('tmux-window-list'));
        final top = tester.getTopLeft(viewport) - tester.getTopLeft(bar);
        final x = tester.getSize(viewport).width ~/ 2;
        // Sample clear space on either side of the fixed handle/list boundary.
        Future<(int, int)> backgroundPixels() async {
          final image = await captureImage(tester.element(bar));
          try {
            final bytes = (await image.toByteData())!;
            int pixel(int y) => bytes.getUint32((image.width * y + x) * 4);
            return (pixel(top.dy.round() - 4), pixel(top.dy.round() + 4));
          } finally {
            image.dispose();
          }
        }

        final before = await tester.runAsync(backgroundPixels);
        expect(before!.$1, isNot(before.$2));
        final row = find.byKey(const ValueKey('monkeymux-window-0'));
        Scrollable.of(tester.element(row)).position
            .jumpTo(tester.getSize(row).height / 2);
        await tester.pumpAndSettle();
        expect(tester.getRect(row).top, lessThan(tester.getRect(viewport).top));
        expect(await tester.runAsync(backgroundPixels), before);
      });

      // MonkeyMux renumbers its windows when one closes, and a window_updated
      // computed before the renumber can arrive after the new window list, so
      // two windows briefly report the same index. Rows keyed by index then
      // collided. Release builds skip the duplicate-key check, and Flutter
      // left one row orphaned in the list, still painting but no longer
      // updated. After the bar next moved, that row's ink well rebuilt against
      // an unmounted MediaQuery and threw, and its error box filled the list
      // with grey.
      const renumberedWindows = [
        TmuxWindow(index: 0, id: '@1', name: 'shell', isActive: true),
        TmuxWindow(index: 1, id: '@3', name: 'build', isActive: false),
        TmuxWindow(index: 2, id: '@4', name: 'logs', isActive: false),
      ];
      // The update for @3 that was sent before @2 closed moved it to index 2.
      const staleBuildSnapshot = TmuxWindowSnapshotEvent(
        TmuxWindow(index: 2, id: '@3', name: 'build (stale)', isActive: false),
      );

      testWidgets('bar keeps both windows that briefly share an index', (
        tester,
      ) async {
        final events = StreamController<TmuxWindowChangeEvent>();
        addTearDown(events.close);
        when(() => tmuxService.listWindows(session, 'main'))
            .thenAnswer((_) async => renumberedWindows);
        when(() => tmuxService.watchWindowChanges(session, any()))
            .thenAnswer((_) => events.stream);
        when(() => tmuxService.prefetchInstalledAgentTools(session))
            .thenAnswer((_) async {});
        final database = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(database.close);
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              databaseProvider.overrideWithValue(database),
              tmuxServiceProvider.overrideWithValue(tmuxService),
              localNotificationServiceProvider.overrideWithValue(
                _RecordingNotifications(),
              ),
              hostNotificationPrefsProvider.overrideWith(
                (ref, hostId) => Stream.value(const HostNotificationPrefs()),
              ),
              agentLaunchPresetServiceProvider.overrideWithValue(presetService),
            ],
            child: MaterialApp(
              home: Scaffold(
                body: Consumer(
                  builder: (context, ref, _) => buildTmuxExpandableBarTestHost(
                    ref: ref,
                    session: session,
                    remoteMultiplexerService: tmuxService,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(MuxWindowRow), findsNWidgets(3));

        events.add(staleBuildSnapshot);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(tester.takeException(), isNull);
        expect(find.byType(MuxWindowRow), findsNWidgets(3));
        expect(find.text('build (stale)'), findsOneWidget);
        expect(find.text('logs'), findsOneWidget);

        events.add(const TmuxWindowListEvent(renumberedWindows));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(tester.takeException(), isNull);
        expect(find.byType(MuxWindowRow), findsNWidgets(3));
      });

      testWidgets('navigator keeps both windows that briefly share an index', (
        tester,
      ) async {
        final events = StreamController<TmuxWindowChangeEvent>();
        addTearDown(events.close);
        when(() => tmuxService.listWindows(session, 'main'))
            .thenAnswer((_) async => renumberedWindows);
        when(() => tmuxService.watchWindowChanges(session, 'main'))
            .thenAnswer((_) => events.stream);
        await pumpNavigatorHost(tester, tmuxSessionName: 'main');
        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();
        expect(find.byType(MuxWindowRow), findsNWidgets(3));

        events.add(staleBuildSnapshot);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 100));
        expect(tester.takeException(), isNull);
        expect(find.byType(MuxWindowRow), findsNWidgets(3));
        expect(find.text('build (stale)'), findsOneWidget);
        expect(find.text('logs'), findsOneWidget);
      });

      for (final delayedMethod in ['requestPermissions', 'show']) {
        for (final retirement in [
          'activation',
          'removal',
          'disposal',
          'stable identity',
        ]) {
          testWidgets('bar cancels delayed $delayedMethod after $retirement', (
            tester,
          ) async {
            const channel = MethodChannel(
              'dexterous.com/flutter/local_notifications',
            );
            final previousPlatform = FlutterLocalNotificationsPlatform.instance;
            FlutterLocalNotificationsPlatform.instance =
                IOSFlutterLocalNotificationsPlugin();
            debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
            try {
              final notifications = LocalNotificationService();
              final pending = Completer<bool>();
              final delivered = <int>{};
              final shown = <int>[];
              final cancelled = <int>[];
              var started = false;
              // Notification permission comes from the app's permissions
              // channel; the plugin channel only shows and cancels.
              const permissionsChannel = MethodChannel(
                AppPermissionService.channelName,
              );
              tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
                permissionsChannel,
                (call) async {
                  if (delayedMethod == 'requestPermissions' && !started) {
                    started = true;
                    await pending.future;
                  }
                  return 'granted';
                },
              );
              tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
                channel,
                (call) async {
                  if (call.method == 'getNotificationAppLaunchDetails') {
                    return null;
                  }
                  if (call.method == delayedMethod && !started) {
                    started = true;
                    await pending.future;
                  }
                  if (call.method == 'show') {
                    final id = (call.arguments as Map)['id'] as int;
                    shown.add(id);
                    delivered.add(id);
                  } else if (call.method == 'cancel') {
                    final id = call.arguments as int;
                    cancelled.add(id);
                    delivered.remove(id);
                  }
                  return true;
                },
              );
              final events = StreamController<TmuxWindowChangeEvent>();
              addTearDown(() async {
                await events.close();
                notifications.dispose();
                tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
                  channel,
                  null,
                );
                tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
                  permissionsChannel,
                  null,
                );
                FlutterLocalNotificationsPlatform.instance = previousPlatform;
              });
              const shell = TmuxWindow(
                index: 0,
                id: '@1',
                name: 'shell',
                isActive: true,
              );
              const alert = TmuxWindow(
                index: 1,
                name: 'agent',
                isActive: false,
                flags: '!',
              );
              when(() => tmuxService.listWindows(session, 'main'))
                  .thenAnswer((_) async => [shell]);
              when(() => tmuxService.watchWindowChanges(session, 'main'))
                  .thenAnswer((_) => events.stream);
              when(() => tmuxService.prefetchInstalledAgentTools(session))
                  .thenAnswer((_) async {});
              final mux = tmuxService;
              await tester.pumpWidget(
                ProviderScope(
                  overrides: [
                    tmuxServiceProvider.overrideWithValue(tmuxService),
                    agentLaunchPresetServiceProvider.overrideWithValue(
                      presetService,
                    ),
                    localNotificationServiceProvider.overrideWithValue(
                      notifications,
                    ),
                  ],
                  child: MaterialApp(
                    home: Scaffold(
                      body: Consumer(
                        builder: (context, ref, _) =>
                            buildTmuxExpandableBarTestHost(
                              ref: ref,
                              session: session,
                              remoteMultiplexerService: mux,
                            ),
                      ),
                    ),
                  ),
                ),
              );
              await tester.pumpAndSettle();
              events.add(const TmuxWindowListEvent([shell, alert]));
              await tester.pumpAndSettle();
              expect(started, isTrue);
              expect(cancelled, isEmpty);
              final oldId = buildWindowNotificationId(
                session.hostId,
                'main',
                'index:1',
              );
              switch (retirement) {
                case 'activation':
                  events.add(
                    TmuxWindowListEvent([
                      shell.copyWith(isActive: false),
                      alert.copyWith(isActive: true),
                    ]),
                  );
                case 'removal':
                  events.add(const TmuxWindowListEvent([shell]));
                case 'disposal':
                  await tester.pumpWidget(const SizedBox.shrink());
                case 'stable identity':
                  events.add(
                    const TmuxWindowListEvent([
                      shell,
                      TmuxWindow(
                        index: 1,
                        id: '@9',
                        name: 'agent',
                        isActive: false,
                        flags: '!',
                      ),
                    ]),
                  );
              }
              await tester.pump();
              pending.complete(true);
              await tester.pumpAndSettle();
              expect(shown, contains(oldId));
              expect(cancelled, [oldId]);
              expect(
                delivered,
                retirement == 'stable identity'
                    ? {buildWindowNotificationId(session.hostId, 'main', '@9')}
                    : isEmpty,
              );
              if (retirement == 'activation') {
                // An unchanged alert remains acknowledged after leaving the window.
                events.add(const TmuxWindowListEvent([shell, alert]));
                await tester.pumpAndSettle();
                expect(shown, [oldId]);
                expect(cancelled, [oldId]);
              }
              await tester.pumpWidget(const SizedBox.shrink());
              await tester.pumpAndSettle();
              expect(delivered, isEmpty);
              expect(notifications.pendingNotificationOperationCount, 0);
            } finally {
              debugDefaultTargetPlatformOverride = null;
            }
          });
        }
      }

      testWidgets(
        'fallback reload notifies activeWindowChanged when active window switches',
        (tester) async {
          final events = StreamController<TmuxWindowChangeEvent>();
          addTearDown(events.close);
          const first = TmuxWindow(
            index: 0,
            id: '@1',
            name: 'shell',
            isActive: true,
          );
          const second = TmuxWindow(
            index: 1,
            id: '@2',
            name: 'copilot',
            isActive: false,
          );
          var listCall = 0;
          when(() => tmuxService.listWindows(session, 'main'))
              .thenAnswer((_) async {
                listCall += 1;
                if (listCall == 1) {
                  return [first, second];
                }
                if (listCall == 2 || listCall == 4) {
                  return [first, second];
                }
                if (listCall == 5) return [first];
                return [
                  first.copyWith(isActive: false),
                  second.copyWith(isActive: true),
                ];
              });
          when(() => tmuxService.watchWindowChanges(session, 'main'))
              .thenAnswer((_) => events.stream);
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});

          final activeChanges = <bool>[];
          await tester.pumpWidget(
            ProviderScope(
              overrides: [
                tmuxServiceProvider.overrideWithValue(tmuxService),
                agentLaunchPresetServiceProvider.overrideWithValue(
                  presetService,
                ),
                localNotificationServiceProvider.overrideWithValue(
                  _RecordingNotifications(),
                ),
                hostNotificationPrefsProvider.overrideWith(
                  (ref, hostId) => Stream.value(const HostNotificationPrefs()),
                ),
              ],
              child: MaterialApp(
                home: Scaffold(
                  body: Consumer(
                    builder: (context, ref, _) =>
                        buildTmuxExpandableBarTestHost(
                          ref: ref,
                          session: session,
                          remoteMultiplexerService: tmuxService,
                          onWindowStateChanged: (
                            _,
                            _, {
                            required activeWindowChanged,
                          }) => activeChanges.add(activeWindowChanged),
                        ),
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(activeChanges, isEmpty);

          // Reload with unchanged active window reports only the initial
          // non-active reload notification.
          events.add(const TmuxWindowReloadEvent());
          await tester.pumpAndSettle();
          expect(activeChanges, [false]);

          // Reload that discovers a switched active window must surface
          // activeWindowChanged so the terminal resets wheel calibration.
          activeChanges.clear();
          events.add(const TmuxWindowReloadEvent());
          await tester.pumpAndSettle();
          expect(activeChanges, [false, true]);

          // The heartbeat of a silent control channel reports a change only
          // when the list shows one, so an idle session costs no theme work.
          events.add(const TmuxWindowReloadEvent());
          await tester.pumpAndSettle();
          activeChanges.clear();
          events.add(const TmuxWindowReloadEvent(isRoutineCheck: true));
          await tester.pumpAndSettle();
          expect(listCall, 5);
          expect(activeChanges, [false]);
          listCall = 4;
          activeChanges.clear();
          events.add(const TmuxWindowReloadEvent(isRoutineCheck: true));
          await tester.pumpAndSettle();
          expect(activeChanges, isEmpty);

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pumpAndSettle();
        },
      );

      group('bar forwarded notifications', () {
        late _RecordingNotifications notifications;
        late StreamController<TmuxWindowChangeEvent> events;
        const shell = TmuxWindow(
          index: 0,
          id: '@1',
          name: 'shell',
          isActive: true,
        );
        TmuxWindow agent(String id, List<String> payloads, {int first = 1}) =>
            TmuxWindow(
              index: int.parse(id.substring(1)),
              id: id,
              name: 'agent',
              isActive: false,
              pendingNotifications: [
                for (var i = 0; i < payloads.length; i++)
                  MuxWindowNotification(seq: first + i, payload: payloads[i]),
              ],
            );
        Future<void> show(WidgetTester tester, List<TmuxWindow> windows) async {
          events.add(TmuxWindowListEvent([shell, ...windows]));
          await tester.pumpAndSettle();
        }

        Future<void> pumpBar(
          WidgetTester tester, {
          HostNotificationPrefs prefs = const HostNotificationPrefs(),
          Stream<HostNotificationPrefs>? preferenceUpdates,
          AcpSessionKey? activeNativeAcpSessionKey,
          AcpChatActionsController? nativeChatActions,
          FakeAcpSessionManager? acpManager,
          RemoteMuxBackend activeMuxBackend = RemoteMuxBackend.tmux,
          List<TmuxWindow>? initialWindows,
          Stream<AgentUsageRings?>? usageRings,
          Widget? aboveBar,
          bool initiallyExpanded = true,
        }) async {
          addTearDown(windowNotificationSlots.clear);
          notifications = _RecordingNotifications();
          events = StreamController<TmuxWindowChangeEvent>();
          addTearDown(events.close);
          when(() => tmuxService.listWindows(session, 'main'))
              .thenAnswer((_) async => initialWindows ?? [shell]);
          when(() => tmuxService.watchWindowChanges(session, 'main'))
              .thenAnswer((_) => events.stream);
          when(() => tmuxService.prefetchInstalledAgentTools(session))
              .thenAnswer((_) async {});
          await tester.pumpWidget(
            ProviderScope(
              overrides: [
                if (acpManager != null)
                  acpSessionManagerProvider.overrideWithValue(acpManager),
                if (usageRings != null)
                  agentUsageRingsProvider.overrideWith(
                    (ref, request) => usageRings,
                  ),
                tmuxServiceProvider.overrideWithValue(tmuxService),
                agentLaunchPresetServiceProvider.overrideWithValue(
                  presetService,
                ),
                localNotificationServiceProvider.overrideWithValue(
                  notifications,
                ),
                hostNotificationPrefsProvider.overrideWith(
                  (ref, hostId) => preferenceUpdates ?? Stream.value(prefs),
                ),
              ],
              child: MaterialApp(
                home: Scaffold(
                  body: Consumer(
                    builder: (context, ref, _) {
                      final bar = buildTmuxExpandableBarTestHost(
                        ref: ref,
                        session: session,
                        remoteMultiplexerService: tmuxService,
                        activeMuxBackend: activeMuxBackend,
                        activeNativeAcpSessionKey: activeNativeAcpSessionKey,
                        nativeChatActions: nativeChatActions,
                        initiallyExpanded: initiallyExpanded,
                      );
                      if (aboveBar == null) return bar;
                      return Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [aboveBar, bar],
                      );
                    },
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
        }

        // A window that rang and posted a notification in one snapshot is one
        // event: it gets one notification, in its slot, with the program's
        // text rather than the generic bell.
        TmuxWindow ringing(
          String id,
          List<String> payloads, {
          int? bellSequence,
        }) => TmuxWindow(
          bellSequence: bellSequence,
          index: int.parse(id.substring(1)),
          id: id,
          name: 'agent',
          isActive: false,
          flags: '!',
          pendingNotifications: [
            for (var i = 0; i < payloads.length; i++)
              MuxWindowNotification(seq: i + 1, payload: payloads[i]),
          ],
        );

        testWidgets('a bell and a notification from one window post once', (
          tester,
        ) async {
          await pumpBar(tester);
          await show(tester, [
            ringing('@2', ['9;Claude needs your permission']),
          ]);
          final shown = notifications.shown.single;
          expect(shown.body, 'Claude needs your permission');
          expect(
            shown.id,
            buildWindowNotificationId(session.hostId, 'main', '@2'),
          );
        });

        testWidgets('a collapsed bar redraws only for titles it shows', (
          tester,
        ) async {
          TmuxWindow window(int index, String title, {int? epoch}) =>
              TmuxWindow(
                index: index,
                id: '@$index',
                name: 'vim',
                currentCommand: 'vim',
                isActive: index == 0,
                paneTitle: title,
                lastActivityEpochSeconds: epoch,
              );
          await pumpBar(
            tester,
            initiallyExpanded: false,
            initialWindows: [window(0, 'here'), window(1, 'one')],
          );
          final handle = find.byKey(const ValueKey('tmux-handle-bar'));
          Future<void> update(List<TmuxWindow> windows) async {
            events.add(TmuxWindowListEvent(windows));
            await tester.pumpAndSettle();
          }

          final drawn = tester.widget(handle);
          expect(find.textContaining('here'), findsOneWidget);

          await update([window(0, 'here'), window(1, 'two', epoch: 90)]);
          expect(tester.widget(handle), same(drawn));

          await update([window(0, 'there'), window(1, 'two', epoch: 90)]);
          expect(find.textContaining('there'), findsOneWidget);

          await update([window(0, 'there'), window(1, 'three', epoch: 91)]);
          when(() => tmuxService.listWindows(session, 'main'))
              .thenAnswer((_) => Completer<List<TmuxWindow>>().future);
          await tester.tap(handle);
          await tester.pumpAndSettle();
          expect(find.textContaining('three'), findsOneWidget);
          await update([window(0, 'there'), window(1, 'four', epoch: 92)]);
          expect(find.textContaining('four'), findsOneWidget);
        });

        testWidgets(
          'collapsed handle bar aligns its icon, label and chevron with chat '
          'card columns',
          (tester) async {
            await pumpBar(tester);
            final handle = find.byKey(const ValueKey('tmux-handle-bar'));
            final bar = tester.getRect(handle);
            final icon = tester.getRect(
              find
                  .descendant(
                    of: handle,
                    matching: find.byIcon(Icons.window_outlined),
                  )
                  .first,
            );
            final label = tester.getRect(
              find.descendant(of: handle, matching: find.byType(Text)).first,
            );
            final chevron = tester.getRect(
              find.descendant(
                of: handle,
                matching: find.byIcon(Icons.expand_less),
              ),
            );
            final cardLeft =
                bar.left + kAcpMessageThreadPadding.left + AcpCardMetrics.inset;
            expect(
              icon.center.dx,
              moreOrLessEquals(cardLeft + AcpCardMetrics.leadingExtent / 2),
            );
            expect(
              label.left,
              moreOrLessEquals(cardLeft + AcpCardMetrics.textIndent),
            );
            expect(
              chevron.width,
              moreOrLessEquals(AcpCardMetrics.disclosureSize),
            );
            expect(
              chevron.height,
              moreOrLessEquals(AcpCardMetrics.disclosureSize),
            );
            expect(
              bar.right - chevron.right,
              moreOrLessEquals(
                kAcpMessageThreadPadding.right + AcpCardMetrics.inset,
              ),
            );
          },
        );

        testWidgets(
          'collapsed handle bar keeps inset alignment and label clearance '
          'when usage rings are visible',
          (tester) async {
            const rings = AgentUsageRings(shortTerm: 74, weekly: 58);

            // Terminal agent window with 28 pt usage ring.
            await pumpBar(
              tester,
              activeMuxBackend: RemoteMuxBackend.monkeyMux,
              initialWindows: const [
                TmuxWindow(
                  index: 0,
                  id: '@0',
                  name: 'claude',
                  isActive: true,
                  flags: '*',
                  currentCommand: 'claude',
                  agentTool: AgentLaunchTool.claudeCode,
                ),
              ],
              usageRings: Stream.value(rings),
              initiallyExpanded: false,
            );
            final semantics = tester.ensureSemantics();
            try {
              final handle = find.byKey(const ValueKey('tmux-handle-bar'));
              final terminalBar = tester.getRect(handle);
              final terminalRing = tester.getRect(
                find.descendant(
                  of: handle,
                  matching: find.byType(SplitUsageRing),
                ),
              );
              final terminalLabel = tester.getRect(
                find.descendant(of: handle, matching: find.byType(Text)).first,
              );
              final terminalChevron = tester.getRect(
                find.descendant(
                  of: handle,
                  matching: find.byIcon(Icons.expand_less),
                ),
              );
              final terminalCardLeft =
                  terminalBar.left +
                  kAcpMessageThreadPadding.left +
                  AcpCardMetrics.inset;
              expect(terminalRing.size, const Size.square(28));
              expect(terminalRing.left, moreOrLessEquals(terminalCardLeft));
              expect(
                terminalLabel.left - terminalRing.right,
                moreOrLessEquals(AcpCardMetrics.leadingGap),
              );
              expect(
                terminalBar.right - terminalChevron.right,
                moreOrLessEquals(
                  kAcpMessageThreadPadding.right + AcpCardMetrics.inset,
                ),
              );
              final terminalToggle = tester.getSemantics(
                find.bySemanticsLabel(RegExp('^tmux windows:')),
              );
              expect(
                terminalToggle.value,
                '5-hour: 74 percent remaining; weekly: 58 percent remaining',
              );
            } finally {
              semantics.dispose();
              // Let the window list's database subscriptions finish closing.
              await tester.pumpWidget(const SizedBox.shrink());
              await tester.pumpAndSettle();
            }
          },
        );

        for (final inBar in [true, false]) {
          testWidgets(
            'project windows exclude another workspace on the same host (bar=$inBar)',
            (tester) async {
              session =
                  _navigatorSession(
                      project: const HostProject(
                        name: 'main',
                        directory: '/src',
                      ),
                    )
                    ..remoteMuxBackend = RemoteMuxBackend.monkeyMux
                    ..remoteMuxSessionName = 'main';
              // Two chats can use the same directory. Only the server window
              // identifies which workspace owns a conversation.
              final local = fakeAcpSession(title: 'Local task');
              final other = fakeAcpSession(
                key: fakeAcpKey(bridgeId: 'other', acpSessionId: 'other'),
                title: 'Sibling task',
              );
              final manager = FakeAcpSessionManager(sessions: [local, other]);
              final chat = TmuxWindow(
                index: 1,
                id: '@2',
                name: 'native',
                isActive: false,
                nativeAcpBridgeId: local.key.bridgeId,
                nativeAcpProviderId: local.key.providerId,
              );
              final windows = [shell, chat];
              if (inBar) {
                addTearDown(manager.dispose);
                await pumpBar(
                  tester,
                  activeMuxBackend: RemoteMuxBackend.monkeyMux,
                  acpManager: manager,
                  initialWindows: windows,
                );
              } else {
                when(() => tmuxService.watchWindowChanges(session, 'main'))
                    .thenAnswer(
                      (_) => const Stream<TmuxWindowChangeEvent>.empty(),
                    );
                when(() => tmuxService.listWindows(session, 'main'))
                    .thenAnswer((_) async => windows);
                await pumpNavigatorHost(
                  tester,
                  tmuxSessionName: 'main',
                  remoteMuxBackend: RemoteMuxBackend.monkeyMux,
                  acpManager: manager,
                );
                await tester.tap(find.text('Open'));
                await tester.pumpAndSettle();
              }
              expect(find.text('Local task'), findsWidgets);
              expect(find.text('Sibling task'), findsNothing);
              if (inBar) {
                await show(tester, []);
                expect(find.text('Local task'), findsNothing);
                await show(tester, [chat]);
                expect(find.text('Local task'), findsWidgets);
              }
              await tester.pumpWidget(const SizedBox.shrink());
              await tester.pumpAndSettle();
            },
          );
        }

        testWidgets('native handle keeps one label through restore retries', (
          tester,
        ) async {
          final chat = fakeAcpSession(
            key: fakeAcpKey(hostId: session.hostId),
            title: 'Review',
            status: AcpConnectionStatus.initializing,
          ).copyWith(restoringSession: true);
          final manager = FakeAcpSessionManager(sessions: [chat]);
          addTearDown(manager.dispose);
          await pumpBar(
            tester,
            activeMuxBackend: RemoteMuxBackend.monkeyMux,
            activeNativeAcpSessionKey: chat.key,
            acpManager: manager,
            initiallyExpanded: false,
          );
          expect(find.text('Review · resuming'), findsOneWidget);
          final retry = chat.copyWith(status: AcpConnectionStatus.reconnecting);
          manager.emit(AcpSessionManagerState(sessions: [retry]));
          await tester.pumpAndSettle();
          expect(find.text('Review · resuming'), findsOneWidget);

          manager.emit(
            AcpSessionManagerState(
              sessions: [retry.copyWith(restoringSession: false)],
            ),
          );
          await tester.pumpAndSettle();
          expect(find.text('Review · reconnecting'), findsOneWidget);
        });

        testWidgets(
          'native handle stays aligned with the composer as usage loads',
          (tester) async {
            tester.view.devicePixelRatio = 3;
            tester.view.physicalSize = const Size(1280, 2856);
            addTearDown(tester.view.resetDevicePixelRatio);
            addTearDown(tester.view.resetPhysicalSize);
            final handle = find.byKey(const ValueKey('tmux-handle-bar'));
            final nativeKey = fakeAcpKey(
              hostId: session.hostId,
              providerId: AcpBuiltinProviderIds.claudeAgent,
            );
            const title = 'Review the release checklist';
            final chat = fakeAcpSession(key: nativeKey, title: title);
            final acpManager = FakeAcpSessionManager(sessions: [chat]);
            addTearDown(acpManager.dispose);
            final composer = AcpComposerController(
              manager: acpManager,
              sessionKey: nativeKey,
              initialSession: chat,
            );
            addTearDown(composer.dispose);
            final usage = StreamController<AgentUsageRings?>.broadcast();
            addTearDown(usage.close);
            final actions = AcpChatActionsController();
            addTearDown(actions.dispose);
            final owner = Object();
            actions
              ..attach(
                owner,
                openSearch: () {},
                exportTranscript: () {},
                resumeSession: () {},
              )
              ..updateActivityChip(
                owner,
                AcpChatActivityChip(
                  label: '1 subagent · 1 running',
                  icon: Icons.account_tree_outlined,
                  needsInput: false,
                  onTap: () {},
                ),
              );
            await pumpBar(
              tester,
              activeMuxBackend: RemoteMuxBackend.monkeyMux,
              activeNativeAcpSessionKey: nativeKey,
              acpManager: acpManager,
              usageRings: usage.stream,
              initiallyExpanded: false,
              nativeChatActions: actions,
              aboveBar: AcpComposer(
                controller: composer,
                collapsesWhenUnfocused: true,
              ),
            );
            final label = find.descendant(
              of: handle,
              matching: find.textContaining(title),
            );
            final mark = find.byKey(const ValueKey('native-acp-handle-icon'));
            final chevron = find.descendant(
              of: handle,
              matching: find.byIcon(Icons.expand_less),
            );
            final add = tester.getCenter(
              find.byKey(const ValueKey('acp-add-button-visual')),
            );
            final hint = tester.getTopLeft(find.text('Message the agent'));
            final send = tester.getCenter(
              find.byIcon(Icons.arrow_upward_rounded),
            );
            expect(find.byType(SplitUsageRing), findsNothing);
            expect(tester.getCenter(mark).dx, moreOrLessEquals(add.dx));
            expect(tester.getTopLeft(label).dx, moreOrLessEquals(hint.dx));

            usage.add(const AgentUsageRings(shortTerm: 74, weekly: 58));
            await tester.pumpAndSettle();
            final ring = tester.getRect(find.byType(SplitUsageRing));
            expect(ring.size, const Size.square(32));
            expect(ring.center.dx, moreOrLessEquals(add.dx));
            expect(tester.getTopLeft(label).dx, moreOrLessEquals(hint.dx));
            expect(tester.getCenter(chevron).dx, moreOrLessEquals(send.dx));
            expect(
              tester.getCenter(chevron).dy,
              moreOrLessEquals(ring.center.dy),
            );
            expect(
              tester.getCenter(find.text('1 subagent · 1 running')).dy,
              moreOrLessEquals(ring.center.dy),
            );
            final nativeToggle = tester.getSemantics(
              find.bySemanticsLabel(RegExp('^tmux windows:')),
            );
            expect(
              nativeToggle.value,
              '5-hour: 74 percent remaining; weekly: 58 percent remaining',
            );
          },
        );

        testWidgets('collapsed handle bar renders a compact native activity chip beside '
            'the chevron', (tester) async {
          final semantics = tester.ensureSemantics();
          try {
            final nativeKey = fakeAcpKey(hostId: session.hostId);
            final acpManager = FakeAcpSessionManager(
              sessions: [fakeAcpSession(key: nativeKey)],
            );
            addTearDown(acpManager.dispose);
            final actions = AcpChatActionsController();
            final owner = Object();
            var chipTaps = 0;
            addTearDown(actions.dispose);
            actions
              ..attach(
                owner,
                openSearch: () {},
                exportTranscript: () {},
                resumeSession: () {},
              )
              ..updateActivityChip(
                owner,
                AcpChatActivityChip(
                  label: '1 queued',
                  icon: Icons.schedule_rounded,
                  needsInput: false,
                  onTap: () => chipTaps += 1,
                ),
              );

            await pumpBar(
              tester,
              activeNativeAcpSessionKey: nativeKey,
              nativeChatActions: actions,
              acpManager: acpManager,
              initiallyExpanded: false,
            );

            final handle = find.byKey(const ValueKey('tmux-handle-bar'));
            final chip = find.byKey(
              const ValueKey('tmux-handle-activity-chip'),
            );
            expect(chip, findsOneWidget);
            expect(find.text('1 queued'), findsOneWidget);

            final chipRect = tester.getRect(chip);
            final chevronRect = tester.getRect(
              find.descendant(
                of: handle,
                matching: find.byIcon(Icons.expand_less),
              ),
            );
            // Chip hugs its label right beside the chevron without stretching.
            expect(chevronRect.left - chipRect.right, closeTo(8, 2));

            // Both the activity chip and handle toggle expose independent
            // screen-reader tap actions.
            final chipSemanticsFinder = find.bySemanticsLabel(
              'Ongoing activity: 1 queued',
            );
            expect(
              tester.getSemantics(chipSemanticsFinder),
              matchesSemantics(
                isButton: true,
                hasTapAction: true,
                label: 'Ongoing activity: 1 queued',
                hint: 'Show active tasks and subagents',
              ),
            );
            final toggleSemanticsFinder = find.bySemanticsLabel(
              RegExp('^tmux windows:'),
            );
            final toggleLabel = tester
                .getSemantics(toggleSemanticsFinder)
                .label;
            expect(
              tester.getSemantics(toggleSemanticsFinder),
              matchesSemantics(
                isButton: true,
                hasToggledState: true,
                hasTapAction: true,
                label: toggleLabel,
                hint: 'Double tap to show tmux windows',
              ),
            );

            // Activating the chip via assistive tech invokes the chip without
            // expanding the window list.
            final chipSemanticsNode = find.semantics.byLabel(
              'Ongoing activity: 1 queued',
            );
            final toggleSemanticsNode = find.semantics.byLabel(
              RegExp('^tmux windows:'),
            );
            tester.semantics.tap(chipSemanticsNode);
            await tester.pumpAndSettle();
            expect(chipTaps, 1);
            expect(
              tester.getSemantics(toggleSemanticsFinder),
              matchesSemantics(
                isButton: true,
                hasToggledState: true,
                hasTapAction: true,
                label: toggleLabel,
                hint: 'Double tap to show tmux windows',
              ),
            );

            // Activating the handle toggle via assistive tech expands the bar
            // without invoking the chip.
            tester.semantics.tap(toggleSemanticsNode);
            await tester.pumpAndSettle();
            expect(chipTaps, 1);
            expect(
              tester.getSemantics(toggleSemanticsFinder),
              matchesSemantics(
                isButton: true,
                hasToggledState: true,
                isToggled: true,
                hasTapAction: true,
                label: toggleLabel,
                hint: 'Double tap to collapse the tmux window list',
              ),
            );

            // Collapse again and verify pointer taps on the chip work too.
            tester.semantics.tap(toggleSemanticsNode);
            await tester.pumpAndSettle();

            await tester.tap(chip);
            await tester.pumpAndSettle();
            expect(chipTaps, 2);

            actions.updateActivityChip(owner, null);
            await tester.pumpAndSettle();
            expect(chip, findsNothing);
          } finally {
            semantics.dispose();
          }
        });

        testWidgets(
          'renders mono task counter and muted done state on handle chip',
          (tester) async {
            final nativeKey = fakeAcpKey(acpSessionId: 'acp-1');
            final acpManager = FakeAcpSessionManager(
              sessions: [
                fakeAcpSession(
                  key: nativeKey,
                  providerLabel: 'Claude Code',
                  title: 'Tasks session',
                ),
              ],
            );
            addTearDown(acpManager.dispose);

            final actions = AcpChatActionsController();
            final owner = Object();
            addTearDown(actions.dispose);
            actions
              ..attach(
                owner,
                openSearch: () {},
                exportTranscript: () {},
                resumeSession: () {},
              )
              ..updateActivityChip(
                owner,
                AcpChatActivityChip(
                  label: '2 running',
                  counter: '3/7',
                  icon: Icons.graphic_eq_rounded,
                  needsInput: false,
                  onTap: () {},
                ),
              );

            await pumpBar(
              tester,
              activeNativeAcpSessionKey: nativeKey,
              nativeChatActions: actions,
              acpManager: acpManager,
              initiallyExpanded: false,
            );

            final chip = find.byKey(
              const ValueKey('tmux-handle-activity-chip'),
            );
            expect(chip, findsOneWidget);
            expect(
              find.descendant(
                of: chip,
                matching: find.textContaining('2 running · 3/7'),
              ),
              findsOneWidget,
            );
            expect(
              find.bySemanticsLabel('Ongoing activity: 2 running · 3/7'),
              findsOneWidget,
            );

            actions.updateActivityChip(
              owner,
              AcpChatActivityChip(
                label: 'done',
                counter: '7/7',
                counterLeads: true,
                muted: true,
                icon: Icons.task_alt,
                needsInput: false,
                onTap: () {},
              ),
            );
            await tester.pumpAndSettle();

            expect(
              find.descendant(
                of: chip,
                matching: find.textContaining('7/7 done'),
              ),
              findsOneWidget,
            );
            expect(
              find.bySemanticsLabel('Ongoing activity: 7/7 done'),
              findsOneWidget,
            );
          },
        );

        testWidgets(
          'a chat covering the shared terminal receives its bells and notices',
          (tester) async {
            final key = fakeAcpKey(hostId: session.hostId);
            final manager = FakeAcpSessionManager(
              sessions: [fakeAcpSession(key: key)],
            );
            addTearDown(manager.dispose);
            await pumpBar(
              tester,
              activeMuxBackend: RemoteMuxBackend.monkeyMux,
              activeNativeAcpSessionKey: key,
              acpManager: manager,
            );
            events.add(
              TmuxWindowListEvent([ringing('@1', []).copyWith(isActive: true)]),
            );
            await tester.pumpAndSettle();
            expect(notifications.shown, hasLength(1));
            events.add(
              TmuxWindowListEvent([
                agent('@1', ['9;Build finished']).copyWith(isActive: true),
              ]),
            );
            await tester.pumpAndSettle();
            expect(notifications.shown.last.body, 'Build finished');
            events.add(const TmuxWindowListEvent([shell]));
            await tester.pumpAndSettle();
            expect(
              notifications.cleared.last,
              buildWindowNotificationId(session.hostId, 'main', '@1'),
            );
          },
        );

        // While its program waits on the user, a window's bell goes to the
        // slot the push for that request uses (one notification on Android)
        // and says what it waits for; otherwise it stays out of that slot so
        // it never replaces a request.
        testWidgets('a bell while the program waits shares the request slot', (
          tester,
        ) async {
          await pumpBar(tester);
          await show(tester, [
            const TmuxWindow(
              index: 2,
              id: '@2',
              name: 'claude',
              isActive: false,
              flags: '!',
              programStatus: TerminalProgramStatus(
                state: TerminalProgramState.blocked,
                kind: TerminalProgramBlockedKind.permission,
              ),
            ),
            ringing('@3', []),
          ]);
          expect(notifications.shown.map((n) => (n.id, n.body)), [
            (
              buildWindowNotificationId(
                session.hostId,
                'main',
                '@2',
                request: true,
              ),
              'Window #2 needs approval',
            ),
            (
              buildWindowNotificationId(session.hostId, 'main', '@3'),
              'Window #3 needs attention',
            ),
          ]);
        });

        // Closing the bar clears what it showed, except in a request slot:
        // there it may stand in for the approval push it replaced, which the
        // user has not seen.
        testWidgets('closing the bar leaves a bell in a request slot', (
          tester,
        ) async {
          await pumpBar(tester);
          await show(tester, [
            const TmuxWindow(
              index: 2,
              id: '@2',
              name: 'claude',
              isActive: false,
              flags: '!',
              programStatus: TerminalProgramStatus(
                state: TerminalProgramState.blocked,
                kind: TerminalProgramBlockedKind.permission,
              ),
            ),
            ringing('@3', []),
          ]);
          expect(notifications.shown, hasLength(2));
          await tester.pumpWidget(const SizedBox());
          expect(notifications.cleared, [
            buildWindowNotificationId(session.hostId, 'main', '@3'),
          ]);

          // The next bar clears it once the request is resolved.
          await pumpBar(tester);
          await show(tester, [
            const TmuxWindow(
              index: 2,
              id: '@2',
              name: 'claude',
              isActive: false,
            ),
          ]);
          expect(notifications.cleared, [
            buildWindowNotificationId(
              session.hostId,
              'main',
              '@2',
              request: true,
            ),
          ]);
        });

        // A notification posted once the window's program blocked goes to the
        // request slot and replaces the window's earlier one in the other.
        testWidgets('a newer notification in the other slot replaces one', (
          tester,
        ) async {
          await pumpBar(tester);
          await show(tester, [
            agent('@2', ['9;Working on it']),
          ]);
          await show(tester, [
            const TmuxWindow(
              index: 2,
              id: '@2',
              name: 'claude',
              isActive: false,
              programStatus: TerminalProgramStatus(
                state: TerminalProgramState.blocked,
                kind: TerminalProgramBlockedKind.permission,
              ),
              pendingNotifications: [
                MuxWindowNotification(seq: 1, payload: '9;Working on it'),
                MuxWindowNotification(seq: 2, payload: '9;Needs approval'),
              ],
            ),
          ]);
          expect(notifications.shown.map((n) => n.id), [
            buildWindowNotificationId(session.hostId, 'main', '@2'),
            buildWindowNotificationId(
              session.hostId,
              'main',
              '@2',
              request: true,
            ),
          ]);
          expect(notifications.cleared, [
            buildWindowNotificationId(session.hostId, 'main', '@2'),
          ]);
        });

        testWidgets('viewing a still-waiting window clears its kept bell', (
          tester,
        ) async {
          const waiting = TerminalProgramStatus(
            state: TerminalProgramState.blocked,
            kind: TerminalProgramBlockedKind.permission,
          );
          await pumpBar(tester);
          await show(tester, [
            const TmuxWindow(
              index: 2,
              id: '@2',
              name: 'claude',
              isActive: false,
              flags: '!',
              programStatus: waiting,
            ),
          ]);
          await tester.pumpWidget(const SizedBox());
          expect(notifications.cleared, isEmpty);

          // Reopened, the window still waits; once it is the one on screen,
          // its kept bell goes.
          await pumpBar(tester);
          await show(tester, [
            const TmuxWindow(
              index: 2,
              id: '@2',
              name: 'claude',
              isActive: false,
              programStatus: waiting,
            ),
          ]);
          expect(notifications.cleared, isEmpty);
          await show(tester, [
            const TmuxWindow(
              index: 2,
              id: '@2',
              name: 'claude',
              isActive: true,
              programStatus: waiting,
            ),
          ]);
          expect(notifications.cleared, [
            buildWindowNotificationId(
              session.hostId,
              'main',
              '@2',
              request: true,
            ),
          ]);
        });

        // A window's slot has one owner: the newest notification in it. An
        // older or unshown one going away must not clear it.
        testWidgets('a bell keeps its slot when an older notification closes', (
          tester,
        ) async {
          await pumpBar(tester);
          await show(tester, [
            agent('@2', ['99;i=old;Building']),
          ]);
          await show(tester, [
            ringing('@2', ['99;i=old;Building']),
          ]);
          await show(tester, [
            ringing('@2', ['99;i=old;Building', '99;i=old:p=close;']),
          ]);
          expect(notifications.shown, hasLength(2));
          expect(notifications.cleared, isEmpty);
        });

        testWidgets('a notification that never showed cannot clear a bell', (
          tester,
        ) async {
          await pumpBar(
            tester,
            prefs: const HostNotificationPrefs(shellNotifications: false),
          );
          await show(tester, [ringing('@2', [])]);
          await show(tester, [
            ringing('@2', ['99;i=off;Not shown']),
          ]);
          await show(tester, [
            ringing('@2', ['99;i=off;Not shown', '99;i=off:p=close;']),
          ]);
          expect(notifications.shown, hasLength(1));
          expect(notifications.cleared, isEmpty);
        });

        testWidgets('a notification keeps its slot when the bell clears', (
          tester,
        ) async {
          await pumpBar(tester);
          await show(tester, [ringing('@2', [])]);
          await show(tester, [
            ringing('@2', ['9;Build finished']),
          ]);
          // The bell's flag clears; the notification after it stays.
          await show(tester, [
            agent('@2', ['9;Build finished']),
          ]);
          expect(notifications.shown, hasLength(2));
          expect(notifications.cleared, isEmpty);
        });

        testWidgets('the bell still notifies when notifications are off', (
          tester,
        ) async {
          await pumpBar(
            tester,
            prefs: const HostNotificationPrefs(shellNotifications: false),
          );
          await show(tester, [
            ringing('@2', ['9;Claude needs your permission']),
          ]);
          final shown = notifications.shown.single;
          expect(shown.body, isNot('Claude needs your permission'));
          expect(
            shown.id,
            buildWindowNotificationId(session.hostId, 'main', '@2'),
          );
        });

        testWidgets(
          'a live host mute suppresses bells and notices without replay',
          (tester) async {
            final updates = StreamController<HostNotificationPrefs>();
            addTearDown(updates.close);
            await pumpBar(tester, preferenceUpdates: updates.stream);
            const enabled = HostNotificationPrefs();
            const duration = Duration(minutes: 15);
            updates.add(enabled.withMuteUntil(clock.now().add(duration)));
            await tester.pumpAndSettle();
            final muted = [
              ringing('@2', [], bellSequence: 1),
              agent('@3', ['9;Muted']),
            ];
            await show(tester, muted);
            expect(notifications.shown, isEmpty);

            // Expiry needs no preferences update or new connection.
            await tester.pump(duration);
            await show(tester, muted);
            expect(notifications.shown, isEmpty);
            final fresh = [
              ringing('@2', [], bellSequence: 2),
              agent('@3', ['9;Muted', '9;New']),
            ];
            await show(tester, fresh);
            await show(tester, fresh);
            expect(
              notifications.shown.map((n) => n.windowId),
              unorderedEquals(['@2', '@3']),
            );
          },
        );

        testWidgets(
          'a shared terminal behind chat honors mute and the next bell sequence',
          (tester) async {
            final key = fakeAcpKey(hostId: session.hostId);
            final manager = FakeAcpSessionManager(
              sessions: [fakeAcpSession(key: key)],
            );
            addTearDown(manager.dispose);
            final updates = StreamController<HostNotificationPrefs>();
            addTearDown(updates.close);
            await pumpBar(
              tester,
              activeMuxBackend: RemoteMuxBackend.monkeyMux,
              activeNativeAcpSessionKey: key,
              acpManager: manager,
              preferenceUpdates: updates.stream,
            );
            const duration = Duration(minutes: 15);
            updates.add(
              const HostNotificationPrefs().withMuteUntil(
                clock.now().add(duration),
              ),
            );
            await tester.pumpAndSettle();
            Future<void> shared(int sequence) async {
              events.add(
                TmuxWindowListEvent([
                  ringing(
                    '@1',
                    [],
                    bellSequence: sequence,
                  ).copyWith(isActive: true),
                ]),
              );
              await tester.pumpAndSettle();
            }

            await shared(1);
            expect(notifications.shown, isEmpty);
            await tester.pump(duration);
            await shared(1);
            expect(notifications.shown, isEmpty);
            await shared(2);
            await shared(2);
            expect(notifications.shown.single.windowId, '@1');
          },
        );

        testWidgets('remounting the bar cannot replay a muted bell or notice', (
          tester,
        ) async {
          const duration = Duration(minutes: 15);
          await pumpBar(
            tester,
            prefs: const HostNotificationPrefs().withMuteUntil(
              clock.now().add(duration),
            ),
          );
          final muted = [
            ringing('@2', [], bellSequence: 7),
            agent('@3', ['9;Muted']),
          ];
          await show(tester, muted);
          expect(notifications.shown, isEmpty);
          await tester.pumpWidget(const SizedBox());
          await tester.pump(duration);
          await pumpBar(tester, initialWindows: [shell, ...muted]);
          expect(notifications.shown, isEmpty);
          await show(tester, muted);
          expect(notifications.shown, isEmpty);
          final fresh = [
            ringing('@2', [], bellSequence: 8),
            agent('@3', ['9;Muted', '9;New']),
          ];
          await show(tester, fresh);
          await show(tester, fresh);
          expect(
            notifications.shown.map((n) => n.windowId),
            unorderedEquals(['@2', '@3']),
          );
          expect(
            notifications.shown.where((n) => n.body == 'New'),
            hasLength(1),
          );
        });

        testWidgets('a host with shell notifications off forwards none', (
          tester,
        ) async {
          await pumpBar(
            tester,
            prefs: const HostNotificationPrefs(shellNotifications: false),
          );
          await show(tester, [
            agent('@2', ['9;build finished']),
          ]);
          expect(notifications.shown, isEmpty);
        });

        testWidgets('multipart state is not shared between windows', (
          tester,
        ) async {
          await pumpBar(tester);
          await show(tester, [
            agent('@2', ['99;i=1:d=0;Title A']),
            agent('@3', ['99;i=1:p=body:d=1;Body B']),
          ]);
          final shown = notifications.shown.single;
          expect(shown.body, 'Body B');
          expect(shown.title, isNot('Title A'));
          expect(shown.windowId, '@3');
        });

        testWidgets('closing an older identifier keeps the newer one', (
          tester,
        ) async {
          await pumpBar(tester);
          await show(tester, [
            agent('@2', ['99;i=a;A']),
          ]);
          await show(tester, [
            agent('@2', ['99;i=a;A', '99;i=b;B']),
          ]);
          final nativeId = notifications.shown.last.id;
          expect(notifications.shown.map((n) => n.body), ['A', 'B']);
          await show(tester, [
            agent('@2', ['99;i=a;A', '99;i=b;B', '99;i=a:p=close;']),
          ]);
          expect(notifications.cleared, isEmpty);
          await show(tester, [
            agent('@2', [
              '99;i=a;A',
              '99;i=b;B',
              '99;i=a:p=close;',
              '99;i=b:p=close;',
            ]),
          ]);
          expect(notifications.cleared, [nativeId]);
        });

        testWidgets('a replacement server restarting sequences still notifies', (
          tester,
        ) async {
          await pumpBar(tester);
          await show(tester, [
            agent('@2', ['99;i=x:d=0;Half', '99;i=y;Old'], first: 19),
          ]);
          expect(notifications.shown.map((n) => n.body), ['Old']);
          // An ordinary refresh re-reports the same sequence without a repeat.
          await show(tester, [
            agent('@2', ['99;i=x:d=0;Half', '99;i=y;Old'], first: 19),
          ]);
          // The replacement server reuses @2 and counts from 1 again.
          await show(tester, [
            agent('@2', ['99;i=x:p=body;Fresh']),
          ]);
          expect(notifications.shown.map((n) => n.body), ['Old', 'Fresh']);
          expect(notifications.shown.last.title, isNot('Half'));
        });

        for (final (label, replacement, expected) in [
          ('a different entry at it', ['99;i=b;Fresh'], ['Old', 'Fresh']),
          ('an identical refresh of it', ['99;i=a;Old'], ['Old']),
          (
            'a different entry at it and a newer one',
            ['99;i=b;Fresh', '99;i=c;Next'],
            ['Old', 'Fresh', 'Next'],
          ),
        ]) {
          testWidgets('the last seen sequence with $label', (tester) async {
            await pumpBar(tester);
            await show(tester, [
              agent('@2', ['99;i=a;Old']),
            ]);
            // Either the same server refreshes seq 1, or a replacement server
            // reuses @2 and restarts its counter at the seq already seen.
            await show(tester, [agent('@2', replacement)]);
            expect(notifications.shown.map((n) => n.body), expected);
          });
        }
      });

      final windows = [
        const TmuxWindow(
          index: 0,
          name: 'vim',
          isActive: true,
          currentCommand: 'vim',
          currentPath: '/home/user/project',
          paneTitle: '✨ Editing main.dart',
        ),
        const TmuxWindow(
          index: 1,
          name: 'claude',
          isActive: false,
          currentCommand: 'claude',
          idleSeconds: 120,
        ),
        const TmuxWindow(index: 2, name: 'bash', isActive: false),
        const TmuxWindow(
          index: 3,
          name: 'htop',
          isActive: false,
          currentCommand: 'htop',
        ),
      ];

      for (final windowId in <String?>['@9', null]) {
        testWidgets('switch and close retain window ID $windowId', (
          tester,
        ) async {
          when(() => tmuxService.listWindows(session, 'main')).thenAnswer(
            (_) async => [
              windows.first,
              TmuxWindow(
                index: 1,
                id: windowId,
                name: 'target',
                isActive: false,
              ),
            ],
          );
          TmuxNavigatorAction? selected;
          await pumpNavigatorHost(
            tester,
            tmuxSessionName: 'main',
            confirmWindowClose: true,
            onActionSelected: (action) => selected = action,
          );
          await tester.tap(find.text('Open'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('target'));
          await tester.pumpAndSettle();
          expect(selected, isA<TmuxSwitchWindowAction>());
          final switchAction = selected! as TmuxSwitchWindowAction;
          expect(switchAction.windowIndex, 1);
          expect(switchAction.windowId, windowId);

          await tester.tap(find.text('Open'));
          await tester.pumpAndSettle();
          await tester.tap(findTooltip(RegExp('^Close window “')).last);
          await tester.pumpAndSettle();
          await tester.tap(find.widgetWithText(FilledButton, 'Close window'));
          await tester.pumpAndSettle();
          expect(selected, isA<TmuxCloseWindowAction>());
          final closeAction = selected! as TmuxCloseWindowAction;
          expect(closeAction.windowIndex, 1);
          expect(closeAction.windowId, windowId);
        });
      }

      group('opened from a keyboard shortcut', () {
        setUp(() {
          FocusManager.instance.highlightStrategy =
              FocusHighlightStrategy.alwaysTraditional;
        });
        tearDown(() {
          FocusManager.instance.highlightStrategy =
              FocusHighlightStrategy.automatic;
        });

        bool focusShows(String text) {
          final context = FocusManager.instance.primaryFocus?.context;
          return context != null &&
              find
                  .descendant(
                    of: find.byElementPredicate(
                      (element) => identical(element, context),
                    ),
                    matching: find.text(text),
                  )
                  .evaluate()
                  .isNotEmpty;
        }

        testWidgets('focuses the active row; arrows and Return switch', (
          tester,
        ) async {
          when(() => tmuxService.listWindows(session, 'main'))
              .thenAnswer((_) async => windows);
          TmuxNavigatorAction? selected;
          await pumpNavigatorHost(
            tester,
            tmuxSessionName: 'main',
            fromKeyboardShortcut: true,
            onActionSelected: (action) => selected = action,
          );
          await tester.tap(find.text('Open'));
          await tester.pumpAndSettle();

          expect(focusShows('vim'), isTrue);
          await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
          await tester.pump();
          expect(focusShows('Claude Code'), isTrue);
          await tester.sendKeyEvent(LogicalKeyboardKey.enter);
          await tester.pumpAndSettle();

          expect(selected, isA<TmuxSwitchWindowAction>());
          expect((selected! as TmuxSwitchWindowAction).windowIndex, 1);
        });

        testWidgets('focuses the native session on screen', (tester) async {
          final key = fakeAcpKey(
            hostId: session.hostId,
            bridgeId: 'orphan-bridge',
            acpSessionId: 'orphan-session',
          );
          final manager = FakeAcpSessionManager(
            sessions: [fakeAcpSession(key: key, title: 'Orphan chat')],
          );
          when(() => tmuxService.listWindows(session, 'main'))
              .thenAnswer((_) async => windows);
          TmuxNavigatorAction? selected;
          await pumpNavigatorHost(
            tester,
            tmuxSessionName: 'main',
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
            acpManager: manager,
            fromKeyboardShortcut: true,
            activeNativeAcpSessionKey: key,
            onActionSelected: (action) => selected = action,
          );
          await tester.tap(find.text('Open'));
          await tester.pumpAndSettle();

          expect(focusShows('Orphan chat'), isTrue);
          expect(focusShows('vim'), isFalse);
          await tester.sendKeyEvent(LogicalKeyboardKey.enter);
          await tester.pumpAndSettle();

          expect(selected, isA<TmuxOpenAcpSessionAction>());
          expect((selected! as TmuxOpenAcpSessionAction).key, key);
        });

        testWidgets('the shared terminal is selectable behind a chat', (
          tester,
        ) async {
          final key = fakeAcpKey(hostId: session.hostId);
          final manager = FakeAcpSessionManager(
            sessions: [fakeAcpSession(key: key)],
          );
          addTearDown(manager.dispose);
          when(() => tmuxService.listWindows(session, 'main'))
              .thenAnswer((_) async => windows);
          TmuxNavigatorAction? selected;
          await pumpNavigatorHost(
            tester,
            tmuxSessionName: 'main',
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
            acpManager: manager,
            activeNativeAcpSessionKey: key,
            onActionSelected: (action) => selected = action,
          );
          await tester.tap(find.text('Open'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('vim'));
          await tester.pumpAndSettle();
          expect(selected, isA<TmuxSwitchWindowAction>());
          expect((selected! as TmuxSwitchWindowAction).windowIndex, 0);
        });

        testWidgets('Esc closes the sheet', (tester) async {
          when(() => tmuxService.listWindows(session, 'main'))
              .thenAnswer((_) async => windows);
          var closed = false;
          TmuxNavigatorAction? selected;
          await pumpNavigatorHost(
            tester,
            tmuxSessionName: 'main',
            fromKeyboardShortcut: true,
            onActionSelected: (action) {
              closed = true;
              selected = action;
            },
          );
          await tester.tap(find.text('Open'));
          await tester.pumpAndSettle();
          expect(_windowsHeader(), findsOneWidget);

          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
          await tester.pumpAndSettle();

          expect(_windowsHeader(), findsNothing);
          expect(closed, isTrue);
          expect(selected, isNull);
        });
      });

      testWidgets(
        'discloses MonkeyMux terminal shortcuts and cancels a named close',
        (tester) async {
          const sessionName = 'main';

          when(() => tmuxService.listWindows(session, sessionName))
              .thenAnswer((_) async => windows);

          await pumpNavigatorHost(
            tester,
            tmuxSessionName: sessionName,
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
            confirmWindowClose: true,
          );
          await tester.tap(find.text('Open'));
          await tester.pumpAndSettle();

          final toggle = findTooltip('Keyboard shortcuts');
          expect(toggle, findsOneWidget);
          final shortcutButton = find.byKey(
            const ValueKey('mux-shortcuts-toggle'),
          );
          expect(
            tester.getSemantics(shortcutButton),
            isSemantics(
              isButton: true,
              hasExpandedState: true,
              isExpanded: false,
            ),
          );
          expect(find.textContaining('Ctrl-B'), findsNothing);
          expect(find.text('running'), findsNothing);
          await tester.tap(toggle);
          await tester.pumpAndSettle();
          expect(find.textContaining('Ctrl-B'), findsOneWidget);
          expect(
            tester.getSemantics(shortcutButton),
            isSemantics(
              isButton: true,
              hasExpandedState: true,
              isExpanded: true,
            ),
          );
          expect(find.text('& then y'), findsOneWidget);
          expect(find.text('Detach this terminal'), findsOneWidget);
          await tester.tap(toggle);
          await tester.pumpAndSettle();
          expect(find.textContaining('Ctrl-B'), findsNothing);

          final title = windows.first.displayTitle;
          final closeButton = findTooltip('Close window “$title”');
          await tester.tap(closeButton);
          await tester.pumpAndSettle();
          expect(find.text('Close window?'), findsOneWidget);
          expect(find.textContaining('“$title”'), findsOneWidget);
          await tester.tap(find.text('Cancel'));
          await tester.pumpAndSettle();
          expect(_windowsHeader(), findsOneWidget);
        },
      );

      testWidgets(
        'MonkeyMux hides a preferred agent in New window but keeps its open window',
        (tester) async {
          final db = AppDatabase.forTesting(NativeDatabase.memory());
          addTearDown(db.close);
          await SettingsService(db).setJson(SettingKeys.hiddenAgentTools, {
            '${session.hostId}': ['codex'],
          });
          when(() => presetService.getPresetForHost(session.hostId)).thenAnswer(
            (_) async => const AgentLaunchPreset(tool: AgentLaunchTool.codex),
          );
          when(() => tmuxService.detectInstalledAgentTools(session)).thenAnswer(
            (_) async => {AgentLaunchTool.claudeCode, AgentLaunchTool.codex},
          );
          when(() => tmuxService.listWindows(session, 'main')).thenAnswer(
            (_) async => const [
              TmuxWindow(
                index: 0,
                name: 'work',
                isActive: true,
                agentTool: AgentLaunchTool.codex,
              ),
            ],
          );
          await pumpNavigatorHost(
            tester,
            tmuxSessionName: 'main',
            db: db,
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );
          await tester.tap(find.text('Open'));
          await tester.pumpAndSettle();
          expect(find.byKey(const ValueKey('tmux-window-0')), findsOneWidget);
          await tester.tap(find.text('New window'));
          await tester.pumpAndSettle();
          final picker = find.byType(TmuxToolPickerSheet);
          expect(
            find.descendant(of: picker, matching: find.text('Codex')),
            findsNothing,
          );
          expect(
            find.descendant(of: picker, matching: find.text('Claude Code')),
            findsOneWidget,
          );
          expect(find.text('Empty terminal'), findsOneWidget);
        },
      );

      testWidgets('new window picker stays above the visible keyboard', (
        tester,
      ) async {
        tester.view
          ..physicalSize = const Size(390, 844)
          ..devicePixelRatio = 1
          ..viewInsets = const FakeViewPadding(bottom: 240);
        addTearDown(() {
          tester.view
            ..resetPhysicalSize()
            ..resetDevicePixelRatio()
            ..resetViewInsets();
        });

        const tmuxSessionName = 'main';

        when(() => tmuxService.detectInstalledAgentTools(session))
            .thenAnswer((_) async => {AgentLaunchTool.claudeCode});

        when(() => tmuxService.listWindows(session, tmuxSessionName))
            .thenAnswer((_) async => windows);
        when(
          () => discoveryService.discoverSessionsStream(
            session,
            workingDirectory: any(named: 'workingDirectory'),
            maxPerTool: any(named: 'maxPerTool'),
            toolName: any(named: 'toolName'),
          ),
        ).thenAnswer(
          (_) => Stream<DiscoveredSessionsResult>.value(
            DiscoveredSessionsResult(sessions: const <ToolSessionInfo>[]),
          ),
        );

        await pumpNavigatorHost(tester, tmuxSessionName: tmuxSessionName);

        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('New window'));
        await tester.pumpAndSettle();

        expect(find.text('Empty terminal'), findsOneWidget);
        expect(
          tester.getBottomLeft(find.text('Empty terminal')).dy,
          lessThan(844 - 240),
        );
      });

      testWidgets(
        'loads AI session providers only after expanding the section',
        (tester) async {
          const tmuxSessionName = 'main';
          final db = AppDatabase.forTesting(NativeDatabase.memory());
          addTearDown(db.close);

          when(() => tmuxService.detectInstalledAgentTools(session)).thenAnswer(
            (_) async => const <AgentLaunchTool>{AgentLaunchTool.claudeCode},
          );

          when(() => tmuxService.listWindows(session, tmuxSessionName))
              .thenAnswer((_) async => windows);
          when(
            () => discoveryService.discoverSessionsStream(
              session,
              workingDirectory: any(named: 'workingDirectory'),
              maxPerTool: any(named: 'maxPerTool'),
              toolName: any(named: 'toolName'),
              tools: any(named: 'tools'),
            ),
          ).thenAnswer(
            (_) => Stream<DiscoveredSessionsResult>.value(
              DiscoveredSessionsResult(sessions: const <ToolSessionInfo>[]),
            ),
          );

          await tester.pumpWidget(
            ProviderScope(
              overrides: [
                databaseProvider.overrideWithValue(db),
                tmuxServiceProvider.overrideWithValue(tmuxService),
                agentLaunchPresetServiceProvider.overrideWithValue(
                  presetService,
                ),
                agentSessionDiscoveryServiceProvider.overrideWithValue(
                  discoveryService,
                ),
              ],
              child: MaterialApp(
                home: Scaffold(
                  body: Consumer(
                    builder: (context, ref, _) => TextButton(
                      onPressed: () {
                        unawaited(
                          showTmuxNavigator(
                            context: context,
                            session: session,
                            tmuxSessionName: tmuxSessionName,
                            remoteMuxBackend: RemoteMuxBackend.tmux,
                            remoteMultiplexerService: tmuxService,
                            isProUser: true,
                            startClisInYoloMode: false,
                          ),
                        );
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

          await tester.scrollUntilVisible(
            find.text('Recent terminal sessions'),
            160,
            scrollable: find.byType(Scrollable).last,
          );
          expect(find.text('Recent terminal sessions'), findsOneWidget);
          expect(find.text('Claude Code'), findsOneWidget);
          expect(find.byIcon(Icons.expand_more), findsOneWidget);
          expect(find.byIcon(Icons.expand_less), findsNothing);
          verifyNever(
            () => discoveryService.discoverSessionsStream(
              session,
              workingDirectory: any(named: 'workingDirectory'),
              maxPerTool: any(named: 'maxPerTool'),
              toolName: any(named: 'toolName'),
              tools: any(named: 'tools'),
            ),
          );
          verifyNever(() => tmuxService.detectInstalledAgentTools(session));

          await tester.scrollUntilVisible(
            find.text('Recent terminal sessions'),
            160,
            scrollable: find.byType(Scrollable).last,
          );
          await tester.pump();
          await tester.tap(find.text('Recent terminal sessions'));
          await tester.pumpAndSettle();

          expect(find.byIcon(Icons.expand_less), findsOneWidget);
          verify(() => tmuxService.detectInstalledAgentTools(session))
              .called(1);
          verify(
            () => discoveryService.discoverSessionsStream(
              session,
              workingDirectory: any(named: 'workingDirectory'),
              maxPerTool: any(named: 'maxPerTool'),
              toolName: any(named: 'toolName'),
              tools: [AgentLaunchTool.claudeCode],
            ),
          ).called(1);
        },
      );

      testWidgets(
        'running Pi window remains discoverable when history scan is empty',
        (tester) async {
          const tmuxSessionName = 'main';
          const piWindows = <TmuxWindow>[
            TmuxWindow(
              index: 0,
              name: 'pi-live',
              isActive: true,
              currentCommand: 'pi',
              currentPath: '/home/demo/project',
              agentTool: AgentLaunchTool.pi,
              activeAgentSessionId: 'pi-session-id',
              activeAgentSessionConfidence: AgentSessionConfidence.high,
              lastActivityEpochSeconds: 1787301283,
            ),
          ];

          when(() => tmuxService.detectInstalledAgentTools(session)).thenAnswer(
            (_) async => const <AgentLaunchTool>{AgentLaunchTool.pi},
          );

          when(() => tmuxService.listWindows(session, tmuxSessionName))
              .thenAnswer((_) async => piWindows);
          when(
            () => discoveryService.discoverSessionsStream(
              session,
              workingDirectory: any(named: 'workingDirectory'),
              maxPerTool: any(named: 'maxPerTool'),
              toolName: any(named: 'toolName'),
              tools: any(named: 'tools'),
            ),
          ).thenAnswer(
            (invocation) => Stream<DiscoveredSessionsResult>.value(
              DiscoveredSessionsResult(
                sessions: const <ToolSessionInfo>[],
                attemptedTools: invocation.namedArguments[#toolName] == null
                    ? const <String>[]
                    : <String>[invocation.namedArguments[#toolName] as String],
              ),
            ),
          );

          await pumpNavigatorHost(
            tester,
            tmuxSessionName: tmuxSessionName,
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          );

          await tester.tap(find.text('Open'));
          await tester.pumpAndSettle();
          await tester.scrollUntilVisible(
            find.text('Recent terminal sessions'),
            160,
            scrollable: find.byType(Scrollable).last,
          );
          await tester.tap(find.text('Recent terminal sessions'));
          await tester.pumpAndSettle();
          final piProviderTile = tester.widget<ListTile>(
            find.ancestor(
              of: find.text('Pi').last,
              matching: find.byType(ListTile),
            ),
          );
          expect(piProviderTile.onTap, isNotNull);
          piProviderTile.onTap!();
          await tester.pumpAndSettle();

          expect(find.text('Active Pi session'), findsOneWidget);
          expect(find.text('No recent sessions found.'), findsNothing);
        },
      );

      testWidgets('resumes a supported history session as native ACP', (
        tester,
      ) async {
        const tmuxSessionName = 'main';
        const codexSession = ToolSessionInfo(
          toolName: 'Codex',
          sessionId: 'codex-session',
          workingDirectory: '/home/demo/project',
          summary: 'Resume codex work',
        );
        TmuxNavigatorAction? selectedAction;

        when(() => tmuxService.detectInstalledAgentTools(session)).thenAnswer(
          (_) async => const <AgentLaunchTool>{AgentLaunchTool.codex},
        );

        when(() => tmuxService.listWindows(session, tmuxSessionName))
            .thenAnswer((_) async => windows);
        when(
          () => discoveryService.discoverSessionsStream(
            session,
            workingDirectory: any(named: 'workingDirectory'),
            maxPerTool: any(named: 'maxPerTool'),
            toolName: any(named: 'toolName'),
            tools: any(named: 'tools'),
          ),
        ).thenAnswer((invocation) {
          final toolName = invocation.namedArguments[#toolName] as String?;
          return Stream<DiscoveredSessionsResult>.value(
            DiscoveredSessionsResult(
              sessions: toolName == 'Codex'
                  ? const <ToolSessionInfo>[codexSession]
                  : const <ToolSessionInfo>[],
              attemptedTools: toolName == null ? const <String>[] : [toolName],
            ),
          );
        });
        when(
          () => discoveryService.buildResumeCommand(
            codexSession,
            startInYoloMode: true,
          ),
        ).thenReturn("codex --yolo resume 'codex-session'");

        await pumpNavigatorHost(
          tester,
          tmuxSessionName: tmuxSessionName,
          remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          startClisInYoloMode: true,
          onActionSelected: (action) => selectedAction = action,
        );

        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();
        await tester.scrollUntilVisible(
          find.text('Recent terminal sessions'),
          160,
          scrollable: find.byType(Scrollable).last,
        );
        await tester.pump();
        await tester.tap(find.text('Recent terminal sessions'));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('Codex'));
        await tester.pump();
        await tester.tap(find.text('Codex'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Resume codex work'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Native chat'));
        await tester.pumpAndSettle();

        expect(selectedAction, isA<TmuxResumeAcpSessionAction>());
        final resumeAction = selectedAction! as TmuxResumeAcpSessionAction;
        expect(resumeAction.providerId, AcpBuiltinProviderIds.codex);
        expect(resumeAction.acpSessionId, codexSession.sessionId);
        expect(resumeAction.workingDirectory, '/home/demo/project');
        verifyNever(
          () => discoveryService.buildResumeCommand(
            codexSession,
            startInYoloMode: true,
          ),
        );
      });

      testWidgets('looks agents up while the new window picker is open', (
        tester,
      ) async {
        final db = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(db.close);
        for (final (backend, lookups) in [
          (RemoteMuxBackend.monkeyMux, 1),
          (RemoteMuxBackend.tmux, 0),
        ]) {
          final client = MockSshClient();
          final commands = <String>[];
          when(() => client.remoteVersion).thenReturn('SSH-2.0-OpenSSH_9.6');
          when(() => client.execute(any(), pty: any(named: 'pty')))
              .thenAnswer((call) async {
                commands.add(call.positionalArguments.single as String);
                throw StateError('No channel');
              });
          final session = SshSession(
            connectionId: backend == RemoteMuxBackend.tmux ? 303 : 304,
            hostId: 1,
            client: client,
            config: const SshConnectionConfig(
              hostname: 'example.com',
              port: 22,
              username: 'demo',
            ),
          );
          final tmux = _MockTmuxService();
          when(() => tmux.detectInstalledAgentTools(session))
              .thenAnswer((_) async => const {});
          await tester.pumpWidget(
            ProviderScope(
              key: ValueKey(backend),
              overrides: [
                hostAgentFeaturesReaderProvider.overrideWithValue(
                  (_) async => const HostAgentFeatures(),
                ),
                databaseProvider.overrideWithValue(db),
                tmuxServiceProvider.overrideWithValue(tmux),
              ],
              child: MaterialApp(
                home: Scaffold(
                  body: Consumer(
                    builder: (context, ref, _) => TextButton(
                      onPressed: () => pickTmuxNewWindowAction(
                        context: context,
                        ref: ref,
                        session: session,
                        remoteMuxBackend: backend,
                        isProUser: true,
                        startClisInYoloMode: false,
                        agentWindowModePreference:
                            AgentWindowModePreference.preferNative,
                      ),
                      child: const Text('Pick'),
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.tap(find.text('Pick'));
          await tester.pumpAndSettle();
          expect(find.text('Empty terminal'), findsOneWidget);
          expect(
            commands.where(
              (command) => command.contains(acpExecutableProbeCompleteMarker),
            ),
            hasLength(lookups),
          );
        }
      });

      testWidgets(
        'pickTmuxNewWindowAction resolves secondary executables for Windows OpenCode and POSIX Copilot',
        (tester) async {
          final db = AppDatabase.forTesting(NativeDatabase.memory());
          addTearDown(db.close);
          for (final (windows, tool, resolvedExecutable) in [
            (true, AgentLaunchTool.openCode, 'opencode2'),
            (false, AgentLaunchTool.copilotCli, 'github-copilot'),
          ]) {
            final client = MockSshClient();
            when(() => client.remoteVersion).thenReturn(
              windows
                  ? 'SSH-2.0-OpenSSH_for_Windows_9.5'
                  : 'SSH-2.0-OpenSSH_9.6',
            );
            final testSession = SshSession(
              connectionId: windows ? 301 : 302,
              hostId: 1,
              client: client,
              config: const SshConnectionConfig(
                hostname: 'example.com',
                port: 22,
                username: 'demo',
              ),
            );
            final mockTmux = _MockTmuxService();
            when(() => mockTmux.detectInstalledAgentTools(testSession))
                .thenAnswer((_) async => {tool});
            when(() => mockTmux.resolveAgentToolExecutable(testSession, tool))
                .thenAnswer((_) async => resolvedExecutable);

            TmuxNavigatorAction? picked;
            await tester.pumpWidget(
              ProviderScope(
                overrides: [
                  hostAgentFeaturesReaderProvider.overrideWithValue(
                    (_) async => const HostAgentFeatures(),
                  ),
                  databaseProvider.overrideWithValue(db),
                  tmuxServiceProvider.overrideWithValue(mockTmux),
                ],
                child: MaterialApp(
                  home: Scaffold(
                    body: Consumer(
                      builder: (context, ref, _) => TextButton(
                        onPressed: () async {
                          picked = await pickTmuxNewWindowAction(
                            context: context,
                            ref: ref,
                            session: testSession,
                            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
                            isProUser: true,
                            startClisInYoloMode: false,
                            agentWindowModePreference:
                                AgentWindowModePreference.preferTerminal,
                          );
                        },
                        child: const Text('Pick'),
                      ),
                    ),
                  ),
                ),
              ),
            );
            await tester.tap(find.text('Pick'));
            await tester.pumpAndSettle();
            await tester.tap(find.text(tool.label));
            await tester.pumpAndSettle();

            expect(picked, isA<TmuxNewWindowAction>());
            final created = picked! as TmuxNewWindowAction;
            expect(created.agentTool, tool);
            if (windows) {
              expect(
                decodeEncodedPowerShell(created.command!),
                "& 'opencode2'",
              );
            } else {
              expect(created.command, "'github-copilot'");
            }
          }
        },
      );

      testWidgets(
        'renders the terminal window snapshot before its refresh returns',
        (tester) async {
          const tmuxSessionName = 'main';
          const cached = <TmuxWindow>[
            TmuxWindow(index: 0, name: 'cached-shell', isActive: true),
            TmuxWindow(index: 1, name: 'cached-editor', isActive: false),
          ];
          final refresh = Completer<List<TmuxWindow>>();

          when(() => tmuxService.detectInstalledAgentTools(session))
              .thenAnswer((_) async => const <AgentLaunchTool>{});
          when(() => tmuxService.listWindows(session, tmuxSessionName))
              .thenAnswer((_) => refresh.future);
          when(
            () => discoveryService.discoverSessionsStream(
              session,
              workingDirectory: any(named: 'workingDirectory'),
              maxPerTool: any(named: 'maxPerTool'),
              toolName: any(named: 'toolName'),
            ),
          ).thenAnswer(
            (_) => Stream<DiscoveredSessionsResult>.value(
              DiscoveredSessionsResult(sessions: const <ToolSessionInfo>[]),
            ),
          );

          await pumpNavigatorHost(
            tester,
            tmuxSessionName: tmuxSessionName,
            initialWindows: cached,
          );
          await tester.tap(find.text('Open'));
          await tester.pump();

          expect(find.textContaining('cached-shell'), findsWidgets);
          expect(find.textContaining('cached-editor'), findsWidgets);
          expect(find.byType(CircularProgressIndicator), findsNothing);

          refresh.complete(const <TmuxWindow>[
            TmuxWindow(index: 0, name: 'cached-shell', isActive: true),
            TmuxWindow(index: 1, name: 'fresh-editor', isActive: false),
          ]);
          await tester.pumpAndSettle();

          expect(find.textContaining('fresh-editor'), findsWidgets);
          expect(find.textContaining('cached-editor'), findsNothing);
        },
      );

      testWidgets('says when the snapshot it shows could not be refreshed', (
        tester,
      ) async {
        const tmuxSessionName = 'main';
        const cached = <TmuxWindow>[
          TmuxWindow(index: 0, name: 'cached-shell', isActive: true),
        ];
        var fail = true;
        when(() => tmuxService.detectInstalledAgentTools(session))
            .thenAnswer((_) async => const <AgentLaunchTool>{});
        when(() => tmuxService.listWindows(session, tmuxSessionName))
            .thenAnswer((_) async {
              if (fail) throw Exception('connection lost');
              return const <TmuxWindow>[
                TmuxWindow(index: 0, name: 'live-shell', isActive: true),
              ];
            });
        when(
          () => discoveryService.discoverSessionsStream(
            session,
            workingDirectory: any(named: 'workingDirectory'),
            maxPerTool: any(named: 'maxPerTool'),
            toolName: any(named: 'toolName'),
          ),
        ).thenAnswer(
          (_) => Stream<DiscoveredSessionsResult>.value(
            DiscoveredSessionsResult(sessions: const <ToolSessionInfo>[]),
          ),
        );

        await pumpNavigatorHost(
          tester,
          tmuxSessionName: tmuxSessionName,
          initialWindows: cached,
        );
        await tester.tap(find.text('Open'));
        await tester.pump();
        await tester.pump();

        expect(find.textContaining('cached-shell'), findsWidgets);
        expect(
          find.text('Could not refresh tmux windows. Showing the last list.'),
          findsOneWidget,
        );

        fail = false;
        // Let the sheet finish sliding in before tapping inside it.
        await tester.pump(const Duration(milliseconds: 500));
        await tester.tap(find.text('Retry'));
        await tester.pumpAndSettle();

        expect(find.textContaining('live-shell'), findsWidgets);
        expect(
          find.text('Could not refresh tmux windows. Showing the last list.'),
          findsNothing,
        );
      });

      testWidgets('an empty reply does not confirm the snapshot it shows', (
        tester,
      ) async {
        const tmuxSessionName = 'main';
        const cached = <TmuxWindow>[
          TmuxWindow(index: 0, name: 'cached-shell', isActive: true),
        ];
        var calls = 0;
        when(() => tmuxService.detectInstalledAgentTools(session))
            .thenAnswer((_) async => const <AgentLaunchTool>{});
        when(() => tmuxService.listWindows(session, tmuxSessionName))
            .thenAnswer((_) async {
              // An empty reply keeps the snapshot; the retry then fails.
              if (calls++ == 0) return const <TmuxWindow>[];
              throw Exception('connection lost');
            });
        when(
          () => discoveryService.discoverSessionsStream(
            session,
            workingDirectory: any(named: 'workingDirectory'),
            maxPerTool: any(named: 'maxPerTool'),
            toolName: any(named: 'toolName'),
          ),
        ).thenAnswer(
          (_) => Stream<DiscoveredSessionsResult>.value(
            DiscoveredSessionsResult(sessions: const <ToolSessionInfo>[]),
          ),
        );

        await pumpNavigatorHost(
          tester,
          tmuxSessionName: tmuxSessionName,
          initialWindows: cached,
        );
        await tester.tap(find.text('Open'));
        await tester.pump();
        await tester.pump();
        expect(calls, 1);
        expect(find.textContaining('cached-shell'), findsWidgets);
        expect(
          find.text('Could not refresh tmux windows. Showing the last list.'),
          findsNothing,
        );

        for (var i = 0; i < 10 && calls < 2; i++) {
          await tester.pump(const Duration(seconds: 1));
        }
        await tester.pump();
        expect(calls, 2);
        expect(find.textContaining('cached-shell'), findsWidgets);
        expect(
          find.text('Could not refresh tmux windows. Showing the last list.'),
          findsOneWidget,
        );
        await tester.pumpWidget(const SizedBox.shrink());
      });

      testWidgets(
        'stops showing an indefinite spinner after repeated empties',
        (tester) async {
          const tmuxSessionName = 'main';

          when(() => tmuxService.detectInstalledAgentTools(session))
              .thenAnswer((_) async => const <AgentLaunchTool>{});

          when(() => tmuxService.listWindows(session, tmuxSessionName))
              .thenAnswer((_) async => const <TmuxWindow>[]);
          when(
            () => discoveryService.discoverSessionsStream(
              session,
              workingDirectory: any(named: 'workingDirectory'),
              maxPerTool: any(named: 'maxPerTool'),
              toolName: any(named: 'toolName'),
            ),
          ).thenAnswer(
            (_) => Stream<DiscoveredSessionsResult>.value(
              DiscoveredSessionsResult(sessions: const <ToolSessionInfo>[]),
            ),
          );

          await pumpNavigatorHost(tester, tmuxSessionName: tmuxSessionName);

          await tester.tap(find.text('Open'));
          await tester.pump();

          expect(find.byType(CircularProgressIndicator), findsWidgets);

          await tester.pump(const Duration(seconds: 2));
          await tester.pump();

          expect(find.text('Could not load tmux windows.'), findsOneWidget);
        },
      );

      test('maps every verified ACP adapter to its terminal tool', () {
        final mapping = nativeAcpProvidersByTool([
          for (final provider in acpBuiltinProviders) provider,
        ]);

        expect(
          mapping[AgentLaunchTool.copilotCli],
          AcpBuiltinProviderIds.copilotCli,
        );
        expect(
          mapping[AgentLaunchTool.claudeCode],
          AcpBuiltinProviderIds.claudeAgent,
        );
        expect(mapping[AgentLaunchTool.codex], AcpBuiltinProviderIds.codex);
        expect(
          mapping[AgentLaunchTool.openCode],
          AcpBuiltinProviderIds.openCode,
        );
        expect(
          mapping[AgentLaunchTool.cursorAgent],
          AcpBuiltinProviderIds.cursorAgent,
        );
        expect(
          mapping[AgentLaunchTool.antigravity],
          AcpBuiltinProviderIds.antigravity,
        );
        expect(mapping[AgentLaunchTool.pi], AcpBuiltinProviderIds.pi);
      });

      test('app preference opens native chat without prompting', () {
        final mode = preferredAgentWindowMode(
          preference: AgentWindowModePreference.preferNative,
        );
        expect(mode, AgentWindowMode.nativeAcp);
        expect(
          agentWindowActionForMode(
            mode: mode!,
            tool: AgentLaunchTool.copilotCli,
            startClisInYoloMode: false,
            providerId: AcpBuiltinProviderIds.copilotCli,
          ),
          isA<TmuxNewAcpSessionAction>(),
        );
      });

      test('free app preference opens terminal without prompting', () {
        final mode = preferredAgentWindowMode(
          preference: AgentWindowModePreference.preferTerminal,
        );
        expect(mode, AgentWindowMode.terminal);
        expect(
          agentWindowActionForMode(
            mode: mode!,
            tool: AgentLaunchTool.openCode,
            startClisInYoloMode: false,
            providerId: AcpBuiltinProviderIds.openCode,
          ),
          isA<TmuxNewWindowAction>(),
        );
      });

      test('telemetryAgentToolName maps every catalog label consistently', () {
        for (final tool in AgentLaunchTool.values) {
          expect(
            telemetryAgentToolName(tool.label),
            tool.name,
            reason: '${tool.label} should map to ${tool.name}',
          );
        }
        expect(telemetryAgentToolName('Cursor Agent'), 'cursorAgent');
        expect(telemetryAgentToolName('claude --resume abc'), 'claudeCode');
        expect(telemetryAgentToolName('Custom CLI'), 'custom_cli');
      });

      test('agentWindowActionForMode forwards windows flag to command', () {
        final action = agentWindowActionForMode(
          mode: AgentWindowMode.terminal,
          tool: AgentLaunchTool.openCode,
          startClisInYoloMode: true,
          providerId: null,
          windows: true,
        ) as TmuxNewWindowAction;
        expect(
          action.command,
          buildAgentToolCommand(
            AgentLaunchTool.openCode,
            startInYoloMode: true,
            windows: true,
          ),
        );
      });

      testWidgets('long press overrides the app preference for one launch', (
        tester,
      ) async {
        TmuxNavigatorAction? result;
        await tester.pumpWidget(
          _pickerHost((context) async {
            result = await showTmuxNewWindowPicker(
              context: context,
              isProUser: true,
              startClisInYoloMode: false,
              agentWindowModePreference: AgentWindowModePreference.preferNative,
              installedToolsFuture: Future.value(const <AgentLaunchTool>{
                AgentLaunchTool.copilotCli,
              }),
              nativeAcpProviderIds: const <AgentLaunchTool, String>{
                AgentLaunchTool.copilotCli: AcpBuiltinProviderIds.copilotCli,
              },
            );
          }),
        );

        await tester.tap(find.text('Open picker'));
        await tester.pumpAndSettle();
        await tester.longPress(find.text('Copilot CLI'));
        await tester.pumpAndSettle();

        expect(find.text('Terminal'), findsOneWidget);
        expect(find.text('Native chat'), findsOneWidget);
        expect(find.text('Remember this choice'), findsOneWidget);

        await tester.tap(find.text('Terminal'));
        await tester.pumpAndSettle();
        expect(result, isA<TmuxNewWindowAction>());
      });

      testWidgets('ellipsis chooses a mode and remembers it app-wide', (
        tester,
      ) async {
        final database = AppDatabase.forTesting(NativeDatabase.memory());
        addTearDown(database.close);
        TmuxNavigatorAction? result;
        await tester.pumpWidget(
          ProviderScope(
            overrides: [databaseProvider.overrideWithValue(database)],
            child: _pickerHost((context) async {
              result = await showTmuxNewWindowPicker(
                context: context,
                isProUser: true,
                startClisInYoloMode: false,
                agentWindowModePreference:
                    AgentWindowModePreference.preferTerminal,
                installedToolsFuture: Future.value(const <AgentLaunchTool>{
                  AgentLaunchTool.copilotCli,
                }),
                nativeAcpProviderIds: const <AgentLaunchTool, String>{
                  AgentLaunchTool.copilotCli: AcpBuiltinProviderIds.copilotCli,
                },
              );
            }),
          ),
        );

        await tester.tap(find.text('Open picker'));
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const ValueKey('agent-window-mode-options-copilotCli')),
        );
        await tester.pumpAndSettle();

        expect(find.text('Terminal'), findsOneWidget);
        expect(find.text('Native chat'), findsOneWidget);
        await tester.tap(find.text('Remember this choice'));
        await tester.pump();
        await tester.tap(find.text('Native chat'));
        await tester.pumpAndSettle();

        expect(result, isA<TmuxNewAcpSessionAction>());
        expect(
          await SettingsService(database)
              .getString(SettingKeys.agentWindowModePreference),
          'native',
        );
      });

      testWidgets('free user can choose terminal for an ACP-capable tool', (
        tester,
      ) async {
        TmuxNavigatorAction? result;
        await tester.pumpWidget(
          _pickerHost((context) async {
            result = await showTmuxNewWindowPicker(
              context: context,
              isProUser: false,
              startClisInYoloMode: false,
              installedToolsFuture: Future.value(const <AgentLaunchTool>{
                AgentLaunchTool.copilotCli,
              }),
              nativeAcpProviderIds: const <AgentLaunchTool, String>{
                AgentLaunchTool.copilotCli: AcpBuiltinProviderIds.copilotCli,
              },
            );
          }),
        );

        await tester.tap(find.text('Open picker'));
        await tester.pumpAndSettle();
        expect(find.byIcon(Icons.more_horiz_rounded), findsOneWidget);

        await tester.tap(find.text('Copilot CLI'));
        await tester.pumpAndSettle();
        expect(find.text('Terminal'), findsOneWidget);
        expect(find.text('Native chat'), findsOneWidget);
        expect(find.byType(PremiumBadge), findsNothing);

        await tester.tap(find.text('Terminal'));
        await tester.pumpAndSettle();

        expect(result, isA<TmuxNewWindowAction>());
        expect(
          (result! as TmuxNewWindowAction).agentTool,
          AgentLaunchTool.copilotCli,
        );
      });

      testWidgets('terminal/native selector stays above the keyboard', (
        tester,
      ) async {
        tester.view
          ..physicalSize = const Size(390, 844)
          ..devicePixelRatio = 1
          ..viewInsets = const FakeViewPadding(bottom: 300);
        addTearDown(() {
          tester.view
            ..resetPhysicalSize()
            ..resetDevicePixelRatio()
            ..resetViewInsets();
        });
        await tester.pumpWidget(
          _pickerHost(
            (context) => showTmuxNewWindowPicker(
              context: context,
              isProUser: true,
              startClisInYoloMode: false,
              installedToolsFuture: Future.value(const <AgentLaunchTool>{
                AgentLaunchTool.copilotCli,
              }),
              nativeAcpProviderIds: const <AgentLaunchTool, String>{
                AgentLaunchTool.copilotCli: AcpBuiltinProviderIds.copilotCli,
              },
            ),
          ),
        );

        await tester.tap(find.text('Open picker'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Copilot CLI'));
        await tester.pumpAndSettle();

        final nativeChat = find.text('Native chat');
        expect(nativeChat, findsOneWidget);
        expect(tester.getBottomLeft(nativeChat).dy, lessThan(844 - 300));
        expect(
          tester
              .widgetList<AnimatedPadding>(find.byType(AnimatedPadding))
              .any(
                (widget) =>
                    widget.padding == const EdgeInsets.only(bottom: 300),
              ),
          isTrue,
        );
      });

      testWidgets('picker and mode selector line up beside a vertical bar', (
        tester,
      ) async {
        // iPhone Duo's inner display held wide, with the bar on the right.
        const insets = FakeViewPadding(left: 16, right: 84, bottom: 34);
        tester.view
          ..physicalSize = const Size(951, 669)
          ..devicePixelRatio = 1
          ..padding = insets
          ..viewPadding = insets;
        addTearDown(tester.view.reset);
        await tester.pumpWidget(
          _pickerHost(
            (context) => showTmuxNewWindowPicker(
              context: context,
              isProUser: true,
              startClisInYoloMode: false,
              installedToolsFuture: Future.value(const <AgentLaunchTool>{
                AgentLaunchTool.copilotCli,
              }),
              nativeAcpProviderIds: const <AgentLaunchTool, String>{
                AgentLaunchTool.copilotCli: AcpBuiltinProviderIds.copilotCli,
              },
            ),
          ),
        );
        Rect sheetRect() => tester.getRect(
          find
              .descendant(
                of: find.byType(BottomSheet).last,
                matching: find.byType(Material),
              )
              .first,
        );

        await tester.tap(find.text('Open picker'));
        await tester.pumpAndSettle();
        final picker = sheetRect();
        final row = tester.getRect(
          find.widgetWithText(ListTile, 'Copilot CLI'),
        );
        expect(picker.width, 640);
        expect(picker.right, lessThan(951 - 84));
        expect(row.left, picker.left);
        expect(row.right, picker.right);
        // The dots fill 12 of the 18 wide icon, and keep about the margin
        // that the agent's icon has on the other side.
        final agentIcon = tester.getRect(find.byType(AgentToolIcon));
        final dots = tester.getRect(find.byIcon(Icons.more_horiz_rounded));
        expect(agentIcon.left - picker.left, 16);
        expect(picker.right - (dots.right - 3), closeTo(16, 2));

        await tester.tap(find.text('Copilot CLI'));
        await tester.pumpAndSettle();
        final selector = sheetRect();
        expect(selector.left, picker.left);
        expect(selector.right, picker.right);

        // The header, the modes and the checkbox share an icon column and a
        // text column.
        final sheet = find.byType(BottomSheet).last;
        Finder inSheet(Finder matching) =>
            find.descendant(of: sheet, matching: matching);
        final iconCenter = tester
            .getCenter(inSheet(find.byIcon(Icons.terminal_outlined)))
            .dx;
        for (final icon in [
          find.byType(AgentToolIcon),
          find.byIcon(Icons.chat_bubble_outline),
          find.byType(Checkbox),
        ]) {
          expect(tester.getCenter(inSheet(icon)).dx, iconCenter);
        }
        final titleLeft = tester.getTopLeft(inSheet(find.text('Terminal'))).dx;
        for (final title in [
          'Copilot CLI',
          'Native chat',
          'Remember this choice',
        ]) {
          expect(tester.getTopLeft(inSheet(find.text(title))).dx, titleLeft);
        }
      });

      testWidgets('Pro user can choose terminal mode for an ACP-capable tool', (
        tester,
      ) async {
        TmuxNavigatorAction? result;
        await tester.pumpWidget(
          _pickerHost((context) async {
            result = await showTmuxNewWindowPicker(
              context: context,
              isProUser: true,
              startClisInYoloMode: false,
              installedToolsFuture: Future.value(const <AgentLaunchTool>{
                AgentLaunchTool.openCode,
              }),
              nativeAcpProviderIds: const <AgentLaunchTool, String>{
                AgentLaunchTool.openCode: AcpBuiltinProviderIds.openCode,
              },
            );
          }),
        );

        await tester.tap(find.text('Open picker'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('OpenCode'));
        await tester.pumpAndSettle();
        final terminalTile = tester.widget<ListTile>(
          find.widgetWithText(ListTile, 'Terminal'),
        );
        expect(terminalTile.enabled, isTrue);

        await tester.tap(find.text('Terminal'));
        await tester.pumpAndSettle();

        expect(result, isA<TmuxNewWindowAction>());
        final action = result! as TmuxNewWindowAction;
        expect(action.windowName, 'opencode');
        expect(action.agentTool, AgentLaunchTool.openCode);
      });

      test('free tool without ACP support opens a terminal directly', () {
        final mode = preferredAgentWindowMode(
          preference: AgentWindowModePreference.askEveryTime,
          hasNativeProvider: false,
        );
        expect(mode, AgentWindowMode.terminal);
        final action = agentWindowActionForMode(
          mode: mode!,
          tool: AgentLaunchTool.claudeCode,
          startClisInYoloMode: false,
          providerId: null,
        );
        expect(action, isA<TmuxNewWindowAction>());
        expect(
          (action as TmuxNewWindowAction).agentTool,
          AgentLaunchTool.claudeCode,
        );
      });

      testWidgets('tmux navigator remains terminal-only', (tester) async {
        const tmuxSessionName = 'main';
        TmuxNavigatorAction? selected;

        when(() => tmuxService.listWindows(session, tmuxSessionName))
            .thenAnswer((_) async => windows);
        when(() => tmuxService.detectInstalledAgentTools(session)).thenAnswer(
          (_) async => const <AgentLaunchTool>{AgentLaunchTool.copilotCli},
        );

        await pumpNavigatorHost(
          tester,
          tmuxSessionName: tmuxSessionName,
          acpManager: FakeAcpSessionManager(
            sessions: [fakeAcpSession(title: 'Native only')],
          ),
          onActionSelected: (action) => selected = action,
        );

        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();
        expect(find.text('agent windows'), findsNothing);

        await tester.tap(find.text('New window'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Copilot CLI'));
        await tester.pumpAndSettle();

        expect(find.text('Native chat'), findsNothing);
        expect(selected, isA<TmuxNewWindowAction>());
      });

      testWidgets('free navigator offers recent terminal sessions with Pro', (
        tester,
      ) async {
        TmuxNavigatorAction? selected;

        when(() => tmuxService.listWindows(session, 'main'))
            .thenAnswer((_) async => windows);

        await pumpNavigatorHost(
          tester,
          tmuxSessionName: 'main',
          isProUser: false,
          onActionSelected: (action) => selected = action,
        );

        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();
        expect(find.text('Recent terminal sessions'), findsOneWidget);
        expect(
          find.text('Discover and resume agent work across windows'),
          findsOneWidget,
        );

        final upgrade = find.byKey(
          const ValueKey('recent-terminal-sessions-upgrade'),
        );
        await tester.ensureVisible(upgrade);
        await tester.pumpAndSettle();
        await tester.tap(upgrade);
        await tester.pumpAndSettle();
        expect(selected, isA<TmuxUpgradeAction>());
        expect(
          (selected! as TmuxUpgradeAction).feature,
          MonetizationFeature.agentLaunchPresets,
        );
      });

      testWidgets('MonkeyMux navigator lists and opens native ACP sessions', (
        tester,
      ) async {
        const tmuxSessionName = 'main';
        final key = fakeAcpKey();
        final manager = FakeAcpSessionManager(
          sessions: [
            fakeAcpSession(
              key: key,
              title: 'Fix authentication',
              cwd: '/home/dev/monkeyssh',
              promptStatus: AcpPromptStatus.streaming,
              plan: _halfFinishedPlan(AcpPlanPriority.medium),
            ),
            fakeAcpSession(
              key: fakeAcpKey(acpSessionId: 'failed-session'),
              title: 'Failed native session',
              status: AcpConnectionStatus.failed,
            ),
          ],
          recents: [
            AcpRecentSessionRef(
              hostId: key.hostId,
              providerId: key.providerId,
              bridgeId: 'archived-bridge',
              acpSessionId: 'archived-session',
              title: 'Archived native session',
              cwd: '/home/dev/monkeyssh',
              createdAt: DateTime(2025),
              lastActivityAt: DateTime(2026),
            ),
          ],
        );
        TmuxNavigatorAction? selected;

        when(() => tmuxService.listWindows(session, tmuxSessionName))
            .thenAnswer((_) async => windows);

        await pumpNavigatorHost(
          tester,
          tmuxSessionName: tmuxSessionName,
          remoteMuxBackend: RemoteMuxBackend.monkeyMux,
          acpManager: manager,
          onActionSelected: (action) => selected = action,
        );

        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();

        await tester.scrollUntilVisible(
          find.text('agent windows'),
          160,
          scrollable: find.byType(Scrollable).last,
        );
        expect(find.text('agent windows'), findsOneWidget);
        expect(find.text('Fix authentication'), findsOneWidget);
        expect(find.text('Failed native session'), findsNothing);
        expect(find.text('Archived native session'), findsNothing);
        final nativeRow = find.byKey(
          ValueKey('native-acp-session-${key.value}'),
        );
        expect(find.text('Copilot CLI · …/monkeyssh'), findsNothing);
        expect(
          findTooltip('Copilot CLI · /home/dev/monkeyssh'),
          findsOneWidget,
        );
        expect(
          find.descendant(of: nativeRow, matching: find.text('running')),
          findsOneWidget,
        );
        final numberSlot = find.byKey(
          ValueKey('native-acp-number-slot-${key.value}'),
        );
        expect(numberSlot, findsOneWidget);
        expect(
          find.descendant(of: numberSlot, matching: find.text('4')),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: nativeRow,
            matching: find.byIcon(Icons.smart_toy_outlined),
          ),
          findsNothing,
        );
        final scheme = Theme.of(tester.element(nativeRow)).colorScheme;
        final tile = tester.widget<ListTile>(nativeRow);
        expect(tile.minTileHeight, 52);
        expect(tile.visualDensity, VisualDensity.standard);
        final close = find.descendant(
          of: nativeRow,
          matching: findTooltip(RegExp('^Close window “')),
        );
        final target = muxNavigatorMinTouchTarget(
          Theme.of(tester.element(nativeRow)).platform,
        );
        expect(
          tester.getSize(close).shortestSide,
          greaterThanOrEqualTo(target),
        );
        expect(tester.getSize(numberSlot), const Size.square(24));
        final agentIcon = tester.widget<AgentToolIcon>(
          find.descendant(of: nativeRow, matching: find.byType(AgentToolIcon)),
        );
        expect(agentIcon.tool, AgentLaunchTool.copilotCli);
        expect(agentIcon.size, 16);
        expect(agentIcon.color, scheme.onSurfaceVariant);
        expect(
          find.byKey(ValueKey('native-acp-subtitle-${key.value}')),
          findsNothing,
        );
        expect(
          find.byKey(ValueKey('native-acp-indicator-${key.value}')),
          findsOneWidget,
        );
        expect(
          tester.getSize(
            find.byKey(ValueKey('native-acp-indicator-${key.value}')),
          ),
          const Size.square(12),
        );
        expect(
          find.byKey(ValueKey('native-acp-progress-${key.value}')),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: nativeRow,
            matching: findTooltip(RegExp('^Close window “')),
          ),
          findsOneWidget,
        );

        await tester.ensureVisible(find.text('Fix authentication'));
        await tester.pump();
        await tester.tap(find.text('Fix authentication'));
        await tester.pumpAndSettle();

        expect(selected, isA<TmuxOpenAcpSessionAction>());
        expect((selected! as TmuxOpenAcpSessionAction).key, key);
      });

      final locallySelected = ValueVariant<bool>({false, true});
      testWidgets(
        'durable native window keeps panel title badges and progress live',
        (tester) async {
          const tmuxSessionName = 'main';
          final key = fakeAcpKey();
          final showsChat = locallySelected.currentValue!;
          final manager = FakeAcpSessionManager(
            sessions: [
              fakeAcpSession(
                key: fakeAcpKey(acpSessionId: 'sibling'),
                title: 'Another fork',
              ),
              fakeAcpSession(
                key: key,
                title: 'Live panel title',
                promptStatus: AcpPromptStatus.streaming,
                plan: _halfFinishedPlan(AcpPlanPriority.medium),
              ),
            ],
          );
          final windowEvents = StreamController<TmuxWindowChangeEvent>();
          addTearDown(windowEvents.close);
          var windows = <TmuxWindow>[
            TmuxWindow(
              index: 3,
              id: '@4',
              name: 'Copilot CLI',
              isActive: false,
              currentPath: '/home/dev/project',
              nativeAcpBridgeId: key.bridgeId,
              nativeAcpProviderId: key.providerId,
            ),
            const TmuxWindow(
              index: 4,
              id: '@5',
              name: 'Terminal Copilot',
              isActive: false,
              currentCommand: 'copilot',
              currentPath: '/home/dev/project',
              agentTool: AgentLaunchTool.copilotCli,
            ),
            const TmuxWindow(
              index: 5,
              id: '@6',
              name: 'zsh',
              isActive: true,
              currentCommand: 'zsh',
            ),
          ];
          TmuxNavigatorAction? selected;

          when(() => tmuxService.watchWindowChanges(session, tmuxSessionName))
              .thenAnswer((_) => windowEvents.stream);
          when(() => tmuxService.listWindows(session, tmuxSessionName))
              .thenAnswer((_) async => windows);

          await pumpNavigatorHost(
            tester,
            tmuxSessionName: tmuxSessionName,
            remoteMuxBackend: RemoteMuxBackend.monkeyMux,
            acpManager: manager,
            activeNativeAcpSessionKey: showsChat ? key : null,
            onActionSelected: (action) => selected = action,
          );
          await tester.tap(find.text('Open'));
          await tester.pumpAndSettle();

          expect(find.text('Live panel title'), findsOneWidget);
          expect(find.text('agent windows'), findsNothing);
          expect(
            find.byKey(const ValueKey('native-acp-window-indicator-3')),
            findsOneWidget,
          );
          final nativeBadge = find.byKey(
            const ValueKey('native-acp-window-indicator-3'),
          );
          expect(
            find.ancestor(
              of: nativeBadge,
              matching: find.byType(AcpNativeBadgeOverlay),
            ),
            findsOneWidget,
          );
          final nativeRow = find.byKey(const ValueKey('tmux-window-3'));
          expect(
            find.descendant(of: nativeRow, matching: find.text('running')),
            findsOneWidget,
          );
          final scheme = Theme.of(tester.element(nativeRow)).colorScheme;
          final expectedColor = showsChat
              ? scheme.onPrimaryContainer
              : scheme.onSurfaceVariant;
          void expectNativeSelection({required bool serverActive}) {
            final row = tester.widget<MuxWindowRow>(
              find.byKey(muxWindowRowKey(windows.first)),
            );
            // Prove the remote update reached the row even when its tint
            // stays unchanged. This device alone chooses the visible chat.
            expect(row.presentation.window!.isActive, serverActive);
            expect(row.presentation.isActive, showsChat);
            expect(
              tester.getSemantics(nativeRow),
              isSemantics(isSelected: showsChat),
            );
            expect(
              find.descendant(
                of: nativeRow,
                matching: find.byType(MuxWindowStatusBadge),
              ),
              findsOneWidget,
            );
            expect(
              find.descendant(of: nativeRow, matching: find.text('working')),
              findsNothing,
            );
            final icon = tester.widget<AgentToolIcon>(
              find.byKey(const ValueKey('tmux-window-agent-icon-3')),
            );
            expect(icon.color, expectedColor);
            expect(
              tester.widget<AcpNativeBadge>(nativeBadge).color,
              expectedColor,
            );
          }

          expectNativeSelection(serverActive: false);
          final terminalIcon = tester.widget<AgentToolIcon>(
            find.byKey(const ValueKey('tmux-window-agent-icon-4')),
          );
          expect(terminalIcon.color, scheme.onSurfaceVariant);

          List<TmuxWindow> activityWindows({required bool active}) => [
            windows.first.copyWith(isActive: active),
            const TmuxWindow(
              index: 4,
              id: '@5',
              name: 'Terminal Copilot',
              isActive: false,
              agentTool: AgentLaunchTool.copilotCli,
            ),
            TmuxWindow(index: 5, id: '@6', name: 'zsh', isActive: !active),
          ];
          windows = activityWindows(active: true);
          windowEvents.add(TmuxWindowListEvent(windows));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          expectNativeSelection(serverActive: true);

          windows = activityWindows(active: false);
          windowEvents.add(TmuxWindowListEvent(windows));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          expectNativeSelection(serverActive: false);
          expect(
            find.byKey(const ValueKey('native-acp-window-progress-3')),
            findsOneWidget,
          );

          manager.emit(
            AcpSessionManagerState(
              sessions: [
                fakeAcpSession(
                  key: key,
                  title: 'Live panel title',
                  status: AcpConnectionStatus.reconnecting,
                ),
              ],
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          expectNativeSelection(serverActive: false);
          expect(
            find.byKey(const ValueKey('tmux-window-subtitle-3')),
            findsNothing,
          );
          expect(find.text('reconnecting'), findsOneWidget);
          expect(
            find.byKey(const ValueKey('native-acp-window-progress-3')),
            findsNothing,
          );

          manager.emit(
            AcpSessionManagerState(
              sessions: [
                fakeAcpSession(
                  key: key,
                  title: 'Synchronized panel title',
                  promptStatus: AcpPromptStatus.streaming,
                ),
              ],
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 100));
          expect(find.text('Live panel title'), findsNothing);
          expect(find.text('Synchronized panel title'), findsOneWidget);
          expect(
            findTooltip('Close window “Synchronized panel title”'),
            findsOneWidget,
          );
          final progress = find.descendant(
            of: find.byKey(const ValueKey('native-acp-window-progress-3')),
            matching: find.byType(LinearProgressIndicator),
          );
          expect(
            tester.widget<LinearProgressIndicator>(progress).value,
            isNull,
          );

          await tester.tap(find.text('Synchronized panel title'));
          await tester.pumpAndSettle();
          expect(_windowsHeader(), findsNothing);
          if (showsChat) {
            // Re-tapping this row must not redirect to the bridge's first fork.
            expect(selected, isNull);
            return;
          }
          expect(selected, isA<TmuxOpenAcpWindowAction>());
          final action = selected! as TmuxOpenAcpWindowAction;
          expect(action.windowIndex, 3);
          expect(action.requestedSessionId, key.acpSessionId);
          // The id survives another client renumbering earlier windows.
          expect(action.windowId, '@4');
          expect(action.bridgeId, key.bridgeId);
          expect(action.providerId, key.providerId);
        },
        variant: locallySelected,
      );
    });
  });
}

class _MockTmuxService extends Mock implements TmuxService {}

class _MockAgentLaunchPresetService extends Mock
    implements AgentLaunchPresetService {}

class _MockAgentSessionDiscoveryService extends Mock
    implements AgentSessionDiscoveryService {}

Widget _pickerHost(Future<void> Function(BuildContext) open) => MaterialApp(
  home: Scaffold(
    body: Builder(
      builder: (context) => TextButton(
        onPressed: () => unawaited(open(context)),
        child: const Text('Open picker'),
      ),
    ),
  ),
);

SshSession _navigatorSession({HostProject? project}) => SshSession(
  project: project,
  projectBackend: project == null ? null : RemoteMuxBackend.monkeyMux,
  connectionId: 1,
  hostId: 1,
  client: MockSshClient(),
  config: const SshConnectionConfig(
    hostname: 'example.com',
    port: 22,
    username: 'demo',
  ),
);

List<AcpPlanEntry> _halfFinishedPlan(AcpPlanPriority nextPriority) => [
  const AcpPlanEntry(
    content: 'done',
    priority: AcpPlanPriority.high,
    status: AcpPlanStatus.completed,
  ),
  AcpPlanEntry(
    content: 'next',
    priority: nextPriority,
    status: AcpPlanStatus.inProgress,
  ),
];

class _RecordingNotifications extends LocalNotificationService {
  final shown = <({int id, String title, String body, String? windowId})>[];
  final cleared = <int>[];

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
  }) async => shown.add((
    id: notificationId,
    title: title,
    body: body,
    windowId: payload.windowId,
  ));

  @override
  Future<void> clearTerminalNotification(int notificationId) async =>
      cleared.add(notificationId);

  @override
  Future<void> clearWindowNotification(int notificationId) async =>
      cleared.add(notificationId);
}
