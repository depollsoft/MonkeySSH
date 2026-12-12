import 'dart:async';

import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/domain/models/agent_catalog.dart';
import 'package:monkeyssh/domain/models/remote_multiplexer.dart';
import 'package:monkeyssh/domain/models/tmux_state.dart';
import 'package:monkeyssh/domain/services/agent_session_discovery_service.dart';
import 'package:monkeyssh/presentation/controllers/system_keyboard_visibility_controller.dart';
import 'package:monkeyssh/presentation/widgets/agent_tool_icon.dart';
import 'package:monkeyssh/presentation/widgets/agent_tool_marks.dart';
import 'package:monkeyssh/presentation/widgets/system_bottom_inset.dart';
import 'package:monkeyssh/presentation/widgets/tmux_window_navigator.dart';

import '../helpers/keyboard_visibility_channel.dart';

Widget _wrap(Widget child) => MaterialApp(home: Scaffold(body: child));

void registerTmuxToolPickerSheetTests() {
  group('tmux_tool_picker_sheet', () {
    group('AgentToolIcon', () {
      test('window identity color depends only on selection', () {
        const scheme = ColorScheme.light(
          primary: Color(0xFF123456),
          onSurfaceVariant: Color(0xFF654321),
        );

        expect(
          agentWindowIdentityColor(scheme, isActive: true),
          scheme.primary,
        );
        expect(
          agentWindowIdentityColor(scheme, isActive: false),
          scheme.onSurfaceVariant,
        );
      });

      testWidgets('renders a branded svg for a known tool name', (
        tester,
      ) async {
        await tester.pumpWidget(_wrap(const AgentToolIcon(toolName: 'Codex')));

        expect(find.byType(SvgPicture), findsOneWidget);
        expect(find.byIcon(Icons.smart_toy_outlined), findsNothing);
      });

      testWidgets('renders a branded svg for a known tool enum', (
        tester,
      ) async {
        await tester.pumpWidget(
          _wrap(const AgentToolIcon(tool: AgentLaunchTool.copilotCli)),
        );

        expect(find.byType(SvgPicture), findsOneWidget);
        expect(find.byIcon(Icons.smart_toy_outlined), findsNothing);
      });

      testWidgets('renders a branded svg for every supported tool', (
        tester,
      ) async {
        for (final tool in AgentLaunchTool.values) {
          await tester.pumpWidget(_wrap(AgentToolIcon(tool: tool)));
          await tester.pump();

          expect(
            find.byType(SvgPicture),
            findsOneWidget,
            reason: '${tool.name} should render a branded svg',
          );
          expect(
            find.byIcon(Icons.smart_toy_outlined),
            findsNothing,
            reason: '${tool.name} should not fall back to a Material icon',
          );
        }
      });

      testWidgets('falls back to a Material icon for unknown tools', (
        tester,
      ) async {
        await tester.pumpWidget(
          _wrap(
            const AgentToolIcon(
              toolName: 'Unknown CLI',
              fallbackIcon: Icons.terminal,
            ),
          ),
        );

        expect(find.byType(SvgPicture), findsNothing);
        expect(find.byIcon(Icons.terminal), findsOneWidget);
      });

      testWidgets('renders a branded svg for ACP label aliases', (
        tester,
      ) async {
        await tester.pumpWidget(
          _wrap(const AgentToolIcon(toolName: 'Claude Agent')),
        );

        expect(find.byType(SvgPicture), findsOneWidget);
        expect(find.byIcon(Icons.smart_toy_outlined), findsNothing);
      });

      test('museCodeMarkSvg strips sizing and title metadata', () {
        expect(museCodeMarkSvg, isNot(contains('<title>')));
        expect(museCodeMarkSvg, isNot(contains('width=')));
        expect(museCodeMarkSvg, isNot(contains('height=')));
        expect(museCodeMarkSvg, isNot(contains('style=')));
      });
    });

    group('TmuxToolPickerSheet', () {
      testWidgets(
        'new-window route tracks native visibility with stale geometry',
        (tester) async {
          mockKeyboardVisibilityChannel(tester);
          tester.view
            ..physicalSize = const Size(390, 844)
            ..devicePixelRatio = 1
            ..viewInsets = const FakeViewPadding(bottom: 300);
          final keyboard = SystemKeyboardVisibilityController.instance
            ..debugSetVisible(visible: false);
          addTearDown(() {
            keyboard.debugSetVisible(visible: null);
            tester.view
              ..resetPhysicalSize()
              ..resetDevicePixelRatio()
              ..resetViewInsets();
          });

          await tester.pumpWidget(
            MaterialApp(
              builder: (context, child) =>
                  PlatformKeyboardInsetMediaQuery(child: child!),
              home: Builder(
                builder: (context) => Scaffold(
                  resizeToAvoidBottomInset: false,
                  body: TextButton(
                    onPressed: () => unawaited(
                      showTmuxNewWindowPicker(
                        context: context,
                        isProUser: true,
                        startClisInYoloMode: false,
                      ),
                    ),
                    child: const Text('Open picker'),
                  ),
                ),
              ),
            ),
          );
          await tester.pump(staleKeyboardInsetDelay);
          await tester.tap(find.text('Open picker'));
          await tester.pumpAndSettle();

          final pickerPadding = find.descendant(
            of: find.byType(TmuxToolPickerSheet),
            matching: find.byType(AnimatedPadding),
          );

          expect(
            tester.widget<AnimatedPadding>(pickerPadding).padding,
            EdgeInsets.zero,
          );

          keyboard.debugSetVisible(visible: true);
          await tester.pumpAndSettle();

          expect(keyboard.visible, isTrue);
          expect(
            MediaQuery.of(tester.element(find.byType(TmuxToolPickerSheet)))
                .viewInsets
                .bottom,
            300,
          );
          expect(
            tester.widget<AnimatedPadding>(pickerPadding).padding,
            const EdgeInsets.only(bottom: 300),
          );
        },
      );
      testWidgets('shows loading indicator while detection is pending', (
        tester,
      ) async {
        final completer = Completer<Set<AgentLaunchTool>>();
        await tester.pumpWidget(
          _wrap(
            TmuxToolPickerSheet(
              installedToolsFuture: completer.future,
              onToolSelected: (_) {},
              onEmptyWindow: () {},
            ),
          ),
        );

        expect(find.text('Detecting installed CLIs…'), findsOneWidget);
        // No CLI tiles before detection completes.
        expect(find.text('Claude Code'), findsNothing);
        expect(find.text('Codex'), findsNothing);
        // Empty terminal remains available even while loading.
        expect(find.text('Empty terminal'), findsOneWidget);

        completer.complete({AgentLaunchTool.claudeCode});
        await tester.pump();
        expect(find.text('Detecting installed CLIs…'), findsNothing);
      });

      test('omits Gemini while keeping Antigravity selectable', () async {
        final tools = await resolveTmuxNewWindowTools(
          Future.value(AgentLaunchTool.values.toSet()),
        );
        expect(tools.map((tool) => tool.label), isNot(contains('Gemini CLI')));
        expect(
          tools.singleWhere((tool) => tool == AgentLaunchTool.antigravity),
          AgentLaunchTool.antigravity,
        );
      });

      test('renders only detected tools', () async {
        final tools = await resolveTmuxNewWindowTools(
          Future.value({AgentLaunchTool.claudeCode, AgentLaunchTool.codex}),
        );
        expect(
          tools.where((t) => t == AgentLaunchTool.claudeCode),
          hasLength(1),
        );
        expect(tools.where((t) => t == AgentLaunchTool.codex), hasLength(1));
        expect(tools, isNot(contains(AgentLaunchTool.copilotCli)));
        expect(tools.map((tool) => tool.label), isNot(contains('Gemini CLI')));
        expect(tools, isNot(contains(AgentLaunchTool.openCode)));
      });

      testWidgets('shows fallback message when no CLIs are detected', (
        tester,
      ) async {
        await tester.pumpWidget(
          _wrap(
            TmuxToolPickerSheet(
              installedToolsFuture: Future.value(const <AgentLaunchTool>{}),
              onToolSelected: (_) {},
              onEmptyWindow: () {},
            ),
          ),
        );
        await tester.pump();

        expect(find.text('No supported CLIs found on PATH.'), findsOneWidget);
        expect(find.text('Empty terminal'), findsOneWidget);
        for (final tool in AgentLaunchTool.values) {
          expect(find.text(tool.label), findsNothing);
        }
      });

      testWidgets(
        'falls back to active tools when no detection future is provided',
        (tester) async {
          await tester.pumpWidget(
            _wrap(
              TmuxToolPickerSheet(onToolSelected: (_) {}, onEmptyWindow: () {}),
            ),
          );
          await tester.pump();

          for (final tool in AgentLaunchTool.activeDisplayOrder) {
            expect(find.text(tool.label), findsOneWidget);
          }
          expect(find.text(AgentLaunchTool.cursorAgent.label), findsNothing);
        },
      );

      testWidgets(
        'includes deprecated Cursor Agent when preferred or detected',
        (tester) async {
          await tester.pumpWidget(
            _wrap(
              TmuxToolPickerSheet(
                preferredTool: AgentLaunchTool.cursorAgent,
                onToolSelected: (_) {},
                onEmptyWindow: () {},
              ),
            ),
          );
          await tester.pump();

          expect(find.text(AgentLaunchTool.cursorAgent.label), findsOneWidget);
          expect(find.text('Deprecated · use Grok Build'), findsOneWidget);

          await tester.pumpWidget(
            _wrap(
              TmuxToolPickerSheet(
                installedToolsFuture: Future.value({
                  AgentLaunchTool.cursorAgent,
                  AgentLaunchTool.grokBuild,
                }),
                onToolSelected: (_) {},
                onEmptyWindow: () {},
              ),
            ),
          );
          await tester.pump();

          expect(find.text(AgentLaunchTool.cursorAgent.label), findsOneWidget);
          expect(find.text(AgentLaunchTool.grokBuild.label), findsOneWidget);
          expect(find.text('Deprecated · use Grok Build'), findsOneWidget);
        },
      );

      testWidgets('shows fallback message when detection fails', (
        tester,
      ) async {
        final completer = Completer<Set<AgentLaunchTool>>();
        await tester.pumpWidget(
          _wrap(
            TmuxToolPickerSheet(
              installedToolsFuture: completer.future,
              onToolSelected: (_) {},
              onEmptyWindow: () {},
            ),
          ),
        );
        completer.completeError(StateError('detection failed'));
        await tester.pump();

        expect(find.text('No supported CLIs found on PATH.'), findsOneWidget);
        expect(find.text('Empty terminal'), findsOneWidget);
        for (final tool in AgentLaunchTool.values) {
          expect(find.text(tool.label), findsNothing);
        }
      });

      testWidgets('offers an any-agent chat only when it can be started', (
        tester,
      ) async {
        var started = 0;
        Widget sheet({VoidCallback? onAnyAgent}) => _wrap(
          TmuxToolPickerSheet(
            installedToolsFuture: Future.value({AgentLaunchTool.claudeCode}),
            onToolSelected: (_) {},
            onEmptyWindow: () {},
            onAnyAgent: onAnyAgent,
          ),
        );
        await tester.pumpWidget(sheet());
        await tester.pump();
        expect(find.text('Any agent'), findsNothing);

        await tester.pumpWidget(sheet(onAnyAgent: () => started++));
        await tester.pump();
        await tester.tap(find.text('Any agent'));
        expect(started, 1);
      });

      testWidgets('invokes callback when a detected tool is tapped', (
        tester,
      ) async {
        AgentLaunchTool? chosen;
        await tester.pumpWidget(
          _wrap(
            TmuxToolPickerSheet(
              installedToolsFuture: Future.value({
                AgentLaunchTool.claudeCode,
                AgentLaunchTool.antigravity,
              }),
              onToolSelected: (t) => chosen = t,
              onEmptyWindow: () {},
            ),
          ),
        );
        await tester.pump();

        expect(find.text('Empty terminal'), findsOneWidget);

        await tester.tap(find.text('Claude Code'));
        expect(chosen, AgentLaunchTool.claudeCode);
        await tester.ensureVisible(find.text('Antigravity'));
        await tester.tap(find.text('Antigravity'));
        expect(chosen, AgentLaunchTool.antigravity);
      });

      test('moves the preferred tool to the top of the list', () async {
        final tools = await resolveTmuxNewWindowTools(
          Future.value({AgentLaunchTool.claudeCode, AgentLaunchTool.codex}),
          preferredTool: AgentLaunchTool.codex,
        );
        expect(
          tools.indexOf(AgentLaunchTool.codex),
          lessThan(tools.indexOf(AgentLaunchTool.claudeCode)),
        );
      });

      test('resolveResumableInstalledAgentTools keeps only resumable installed or live tools', () {
        final tools = resolveResumableInstalledAgentTools(
          const [
            AgentLaunchTool.openclaw,
            AgentLaunchTool.claudeCode,
            AgentLaunchTool.codex,
          ],
          liveTools: const [AgentLaunchTool.pi, AgentLaunchTool.openclaw],
          preferredTool: AgentLaunchTool.codex,
        );
        expect(tools, const [
          AgentLaunchTool.codex,
          AgentLaunchTool.claudeCode,
          AgentLaunchTool.pi,
        ]);
      });

      test('liveMonkeyMuxAgentSessions skips exited terminal agents and includes initialized built-in native ACP windows', () {
        final sessions = liveMonkeyMuxAgentSessions(
          RemoteMuxBackend.monkeyMux,
          const <TmuxWindow>[
            // Exited terminal agent retaining stale metadata (agentResumable: false).
            TmuxWindow(
              index: 0,
              name: 'claude',
              isActive: false,
              currentCommand: 'zsh',
              agentTool: AgentLaunchTool.claudeCode,
              activeAgentSessionId: 'exited-claude-id',
              activeAgentSessionConfidence: AgentSessionConfidence.high,
              agentResumable: false,
            ),
            // Live terminal Pi session.
            TmuxWindow(
              index: 1,
              name: 'pi',
              isActive: false,
              currentCommand: 'pi',
              agentTool: AgentLaunchTool.pi,
              activeAgentSessionId: 'live-pi-id',
              activeAgentSessionConfidence: AgentSessionConfidence.high,
              agentSessionTitle: 'Live Pi task',
            ),
            // Initialized built-in native ACP Codex window (no terminal fields).
            TmuxWindow(
              index: 2,
              name: 'Codex',
              isActive: true,
              currentPath: '/repo',
              nativeAcpBridgeId: 'bridge-codex',
              nativeAcpProviderId: AcpBuiltinProviderIds.codex,
              nativeAcpSessionId: 'native-codex-id',
              agentSessionTitle: 'Native Codex task',
            ),
            // Non-resumable built-in native ACP OpenClaw window.
            TmuxWindow(
              index: 3,
              name: 'OpenClaw',
              isActive: false,
              nativeAcpBridgeId: 'bridge-openclaw',
              nativeAcpProviderId: AcpBuiltinProviderIds.openClaw,
              nativeAcpSessionId: 'native-openclaw-id',
            ),
            // Any-agent native window (no canonical built-in tool).
            TmuxWindow(
              index: 4,
              name: 'Any agent',
              isActive: false,
              nativeAcpBridgeId: 'bridge-any',
              nativeAcpProviderId: kAgentAnyProviderId,
              nativeAcpSessionId: 'native-any-id',
            ),
          ],
        );

        expect(
          sessions.map((s) => (s.tool, s.sessionId, s.summary)).toList(),
          const [
            (AgentLaunchTool.pi, 'live-pi-id', 'Live Pi task'),
            (AgentLaunchTool.codex, 'native-codex-id', 'Native Codex task'),
          ],
        );
        expect(
          liveMonkeyMuxResumableAgentTools(
            RemoteMuxBackend.monkeyMux,
            const <TmuxWindow>[
              TmuxWindow(
                index: 0,
                name: 'claude',
                isActive: false,
                currentCommand: 'zsh',
                agentTool: AgentLaunchTool.claudeCode,
                activeAgentSessionId: 'exited-claude-id',
                activeAgentSessionConfidence: AgentSessionConfidence.high,
                agentResumable: false,
              ),
              TmuxWindow(
                index: 2,
                name: 'Codex',
                isActive: true,
                nativeAcpBridgeId: 'bridge-codex',
                nativeAcpProviderId: AcpBuiltinProviderIds.codex,
                nativeAcpSessionId: 'native-codex-id',
              ),
            ],
          ),
          const [AgentLaunchTool.codex],
        );
      });

      test('mergeLiveMonkeyMuxAgentSessions preserves incompleteTools and filters live sessions by workingDirectory', () {
        final base = DiscoveredSessionsResult(
          sessions: const <ToolSessionInfo>[
            ToolSessionInfo(
              toolName: 'Claude Code',
              sessionId: 'claude-1',
              workingDirectory: '/project-a',
              summary: 'Scoped Claude work',
            ),
          ],
          attemptedTools: const <String>['Claude Code', 'Codex'],
          incompleteTools: const <String>['Claude Code', 'Codex'],
        );
        const windows = <TmuxWindow>[
          TmuxWindow(
            index: 0,
            name: 'pi-a',
            isActive: true,
            currentCommand: 'pi',
            currentPath: '/project-a/sub',
            agentTool: AgentLaunchTool.pi,
            activeAgentSessionId: 'pi-in-scope',
            activeAgentSessionConfidence: AgentSessionConfidence.high,
            agentSessionTitle: 'In-scope Pi work',
          ),
          TmuxWindow(
            index: 1,
            name: 'pi-b',
            isActive: false,
            currentCommand: 'pi',
            currentPath: '/project-b',
            agentTool: AgentLaunchTool.pi,
            activeAgentSessionId: 'pi-out-of-scope',
            activeAgentSessionConfidence: AgentSessionConfidence.high,
            agentSessionTitle: 'Other repo Pi work',
          ),
        ];

        final merged = mergeLiveMonkeyMuxAgentSessions(
          base,
          backend: RemoteMuxBackend.monkeyMux,
          windows: windows,
          allowedToolNames: const <String>{'Claude Code', 'Pi'},
          workingDirectory: '/project-a',
        );

        expect(merged.sessions.map((s) => s.sessionId).toSet(), const <String>{
          'claude-1',
          'pi-in-scope',
        });
        expect(merged.incompleteTools, const <String>{'Claude Code'});
      });

      test(
        'acpBridgeId scopes native ACP windows without restricting previews',
        () {
          const windows = <TmuxWindow>[
            TmuxWindow(
              index: 0,
              name: 'Codex profile A',
              isActive: true,
              currentPath: '/project-a',
              nativeAcpBridgeId: 'bridge-a',
              nativeAcpProviderId: AcpBuiltinProviderIds.codex,
              nativeAcpSessionId: 'codex-a',
              agentSessionTitle: 'Profile A work',
            ),
            TmuxWindow(
              index: 1,
              name: 'Codex profile B',
              isActive: false,
              currentPath: '/project-a',
              nativeAcpBridgeId: 'bridge-b',
              nativeAcpProviderId: AcpBuiltinProviderIds.codex,
              nativeAcpSessionId: 'codex-b',
              agentSessionTitle: 'Profile B work',
            ),
          ];

          final bridgeScoped = mergeLiveMonkeyMuxAgentSessions(
            DiscoveredSessionsResult(sessions: const <ToolSessionInfo>[]),
            backend: RemoteMuxBackend.monkeyMux,
            windows: windows,
            toolName: 'Codex',
            acpBridgeId: 'bridge-a',
            workingDirectory: '/project-a',
          );
          expect(bridgeScoped.sessions.map((s) => s.sessionId).toList(), const [
            'codex-a',
          ]);

          final unrestricted = mergeLiveMonkeyMuxAgentSessions(
            DiscoveredSessionsResult(sessions: const <ToolSessionInfo>[]),
            backend: RemoteMuxBackend.monkeyMux,
            windows: windows,
            toolName: 'Codex',
            workingDirectory: '/project-a',
          );
          expect(
            unrestricted.sessions.map((s) => s.sessionId).toSet(),
            const <String>{'codex-a', 'codex-b'},
          );
        },
      );
    });
  });
}
