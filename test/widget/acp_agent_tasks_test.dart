import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/domain/models/host_cli_launch_preferences.dart';
import 'package:monkeyssh/domain/models/terminal_theme.dart';
import 'package:monkeyssh/domain/services/acp_session_manager.dart';
import 'package:monkeyssh/domain/services/host_cli_launch_preferences_service.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';
import 'package:monkeyssh/presentation/controllers/acp_chat_actions_controller.dart';
import 'package:monkeyssh/presentation/models/acp_ongoing_activity.dart';
import 'package:monkeyssh/presentation/models/acp_task_board.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart' as ui;
import 'package:monkeyssh/presentation/screens/agent_chat_screen.dart';
import 'package:monkeyssh/presentation/widgets/acp_agent_work_sheet.dart';
import 'package:monkeyssh/presentation/widgets/acp_ongoing_activity_bar.dart';
import 'package:monkeyssh/presentation/widgets/acp_plan.dart';
import 'package:monkeyssh/presentation/widgets/acp_task_section.dart';

import '../helpers/tooltip_finder.dart';
import '../support/fake_acp_session_manager.dart';

class _MockSshService extends Mock implements SshService {}

class _MockHostCliLaunchPreferencesService extends Mock
    implements HostCliLaunchPreferencesService {}

Widget _wrapWidget(Widget child, {ThemeData? theme}) => MaterialApp(
  theme: theme ?? FluttyTheme.dark,
  home: Scaffold(body: child),
);

Widget _wrapChat(
  FakeAcpSessionManager manager, {
  AcpSessionKey? key,
  bool embedded = false,
  bool hostsActivityInBottomBar = false,
  AcpChatActionsController? chatActions,
}) {
  final sessionKey = key ?? fakeAcpKey();
  final ssh = _MockSshService();
  final launchPreferences = _MockHostCliLaunchPreferencesService();
  when(() => ssh.getSessionsForHost(any())).thenReturn(const <SshSession>[]);
  when(() => launchPreferences.getPreferencesForHost(any()))
      .thenAnswer((_) async => const HostCliLaunchPreferences());
  return ProviderScope(
    overrides: [
      acpSessionManagerProvider.overrideWithValue(manager),
      sshServiceProvider.overrideWithValue(ssh),
      hostCliLaunchPreferencesServiceProvider.overrideWithValue(
        launchPreferences,
      ),
    ],
    child: MaterialApp(
      theme: FluttyTheme.dark,
      home: AgentChatScreen(
        hostId: sessionKey.hostId,
        providerId: sessionKey.providerId,
        bridgeId: sessionKey.bridgeId,
        acpSessionId: sessionKey.acpSessionId,
        embedded: embedded,
        connectOnMount: false,
        chatActions: chatActions,
        hostsActivityInBottomBar: hostsActivityInBottomBar,
      ),
    ),
  );
}

void main() {
  group('AcpPlanView quiet-terminal polish', () {
    testWidgets(
      'keeps Signal Teal only on in-progress icon, drops strikethrough, and labels skipped/high',
      (tester) async {
        final plan = ui.AcpPlan(
          items: const [
            ui.AcpPlanItem(
              title: 'Read codebase',
              status: ui.AcpPlanItemStatus.completed,
            ),
            ui.AcpPlanItem(
              title: 'Skipped legacy step',
              status: ui.AcpPlanItemStatus.skipped,
            ),
            ui.AcpPlanItem(
              title: 'Build task board',
              status: ui.AcpPlanItemStatus.inProgress,
              priority: ui.AcpPlanPriority.high,
            ),
            ui.AcpPlanItem(
              title: 'Write tests',
              priority: ui.AcpPlanPriority.high,
            ),
          ],
        );

        await tester.pumpWidget(_wrapWidget(AcpPlanView(plan: plan)));

        expect(find.text('2/4'), findsOneWidget);
        expect(find.text('skipped'), findsOneWidget);
        expect(find.text('high'), findsNWidgets(2));

        final completedText = tester.widget<Text>(find.text('Read codebase'));
        expect(
          completedText.style?.decoration,
          isNot(TextDecoration.lineThrough),
        );

        final scheme = FluttyTheme.dark.colorScheme;
        final completedIcon = tester.widget<Icon>(
          find.byIcon(Icons.check_circle),
        );
        final inProgressIcon = tester.widget<Icon>(find.byIcon(Icons.adjust));
        expect(completedIcon.color, scheme.onSurfaceVariant);
        expect(inProgressIcon.color, isNot(scheme.onSurfaceVariant));
      },
    );
  });

  group('AcpTaskSection', () {
    testWidgets(
      'collapses 3+ completed tasks and expands them on tap, plus Show in chat',
      (tester) async {
        AcpActivityEntryTarget? jumpedTo;
        final board = AcpTaskBoard(
          current: AcpTaskList(
            id: 'plan',
            plan: ui.AcpPlan(
              items: const [
                ui.AcpPlanItem(
                  title: 'Step 1',
                  status: ui.AcpPlanItemStatus.completed,
                ),
                ui.AcpPlanItem(
                  title: 'Step 2',
                  status: ui.AcpPlanItemStatus.completed,
                ),
                ui.AcpPlanItem(
                  title: 'Step 3',
                  status: ui.AcpPlanItemStatus.completed,
                ),
                ui.AcpPlanItem(
                  title: 'Step 4 active',
                  status: ui.AcpPlanItemStatus.inProgress,
                  priority: ui.AcpPlanPriority.high,
                ),
                ui.AcpPlanItem(title: 'Step 5 pending'),
              ],
            ),
            target: const AcpActivityEntryTarget(3, 'plan'),
            updateSequence: 1,
          ),
        );

        await tester.pumpWidget(
          _wrapWidget(
            AcpTaskSection(
              board: board,
              isLive: false,
              onShowInChat: (target) => jumpedTo = target,
            ),
          ),
        );

        expect(find.text('tasks'), findsOneWidget);
        expect(find.text('3/5'), findsOneWidget);
        expect(find.text('last reported'), findsOneWidget);
        expect(find.text('3 completed'), findsOneWidget);
        expect(find.text('Step 1'), findsNothing);
        expect(find.text('Step 4 active'), findsOneWidget);
        expect(find.text('Step 5 pending'), findsOneWidget);
        expect(findTooltip('Show plan in chat'), findsOneWidget);

        await tester.tap(
          find.byKey(const ValueKey('acp-task-completed-toggle')),
        );
        await tester.pumpAndSettle();
        expect(find.text('Step 1'), findsOneWidget);
        expect(find.text('Step 2'), findsOneWidget);
        expect(find.text('Step 3'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('acp-task-show-in-chat')));
        await tester.pump();
        expect(jumpedTo?.id, 'plan');
      },
    );

    testWidgets(
      'compact mode shows 3 representative rows and All N tasks button',
      (tester) async {
        var expandedAll = false;
        final board = AcpTaskBoard(
          current: AcpTaskList(
            id: 'plan',
            plan: ui.AcpPlan(
              items: const [
                ui.AcpPlanItem(
                  title: 'Step 1',
                  status: ui.AcpPlanItemStatus.completed,
                ),
                ui.AcpPlanItem(
                  title: 'Step 2',
                  status: ui.AcpPlanItemStatus.completed,
                ),
                ui.AcpPlanItem(
                  title: 'Step 3 active',
                  status: ui.AcpPlanItemStatus.inProgress,
                ),
                ui.AcpPlanItem(title: 'Step 4 next'),
                ui.AcpPlanItem(title: 'Step 5 later'),
              ],
            ),
            target: const AcpActivityEntryTarget(1, 'plan'),
            updateSequence: 1,
          ),
        );

        await tester.pumpWidget(
          _wrapWidget(
            AcpTaskSection(
              board: board,
              compact: true,
              onShowInChat: (_) {},
              onExpandAll: () => expandedAll = true,
            ),
          ),
        );

        expect(find.text('Step 1'), findsNothing);
        expect(find.text('Step 2'), findsOneWidget);
        expect(find.text('Step 3 active'), findsOneWidget);
        expect(find.text('Step 4 next'), findsOneWidget);
        expect(find.text('Step 5 later'), findsNothing);
        expect(find.text('All 5 tasks'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('acp-task-expand-all')));
        expect(expandedAll, isTrue);
      },
    );

    testWidgets('renders quiet empty state when requested', (tester) async {
      await tester.pumpWidget(
        _wrapWidget(
          AcpTaskSection(
            board: AcpTaskBoard.empty,
            showEmptyState: true,
            onShowInChat: (_) {},
          ),
        ),
      );

      expect(find.text('no tasks yet'), findsOneWidget);
      expect(
        find.text('This agent hasn’t shared a task list in this session.'),
        findsOneWidget,
      );
    });

    testWidgets('maintains readable contrast on terminal-derived light theme', (
      tester,
    ) async {
      final lightTheme = FluttyTheme.fromTerminalTheme(
        const TerminalThemeData(
          id: 'test-light',
          name: 'Test Light',
          isDark: false,
          background: Color(0xFFFDF6E3),
          foreground: Color(0xFF657B83),
          cursor: Color(0xFF268BD2),
          selection: Color(0xFFEEE8D5),
          black: Color(0xFF073642),
          red: Color(0xFFDC322F),
          green: Color(0xFF859900),
          yellow: Color(0xFFB58900),
          blue: Color(0xFF268BD2),
          magenta: Color(0xFFD33682),
          cyan: Color(0xFF2AA198),
          white: Color(0xFFEEE8D5),
          brightBlack: Color(0xFF002B36),
          brightRed: Color(0xFFCB4B16),
          brightGreen: Color(0xFF586E75),
          brightYellow: Color(0xFF657B83),
          brightBlue: Color(0xFF839496),
          brightMagenta: Color(0xFF6C71C4),
          brightCyan: Color(0xFF93A1A1),
          brightWhite: Color(0xFFFDF6E3),
        ),
        brightness: Brightness.light,
      );

      final board = AcpTaskBoard(
        current: AcpTaskList(
          id: 'plan',
          plan: ui.AcpPlan(
            items: const [
              ui.AcpPlanItem(
                title: 'Done',
                status: ui.AcpPlanItemStatus.completed,
              ),
              ui.AcpPlanItem(
                title: 'Active',
                status: ui.AcpPlanItemStatus.inProgress,
              ),
            ],
          ),
          target: const AcpActivityEntryTarget(0, 'plan'),
          updateSequence: 1,
        ),
      );

      await tester.pumpWidget(
        _wrapWidget(
          AcpTaskSection(
            board: board,
            surfaceColor: lightTheme.colorScheme.surfaceContainerLow,
            onShowInChat: (_) {},
          ),
          theme: lightTheme,
        ),
      );

      final surface = lightTheme.colorScheme.surfaceContainerLow;
      final doneText = tester.widget<Text>(find.text('Done'));
      final activeIcon = tester.widget<Icon>(find.byIcon(Icons.adjust));
      expect(
        contrastRatio(doneText.style!.color!, surface),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        contrastRatio(activeIcon.color!, surface),
        greaterThanOrEqualTo(4.5),
      );
    });
  });

  group('AgentChatScreen agent tasks integration', () {
    testWidgets(
      'standalone shows active task bar during turn, hides at idle, and opens Tasks from overflow',
      (tester) async {
        final activeSession = fakeAcpSession().copyWith(
          promptStatus: AcpPromptStatus.streaming,
          plan: const [
            AcpPlanEntry(
              content: 'Inspect files',
              priority: AcpPlanPriority.medium,
              status: AcpPlanStatus.completed,
            ),
            AcpPlanEntry(
              content: 'Implement task sheet',
              priority: AcpPlanPriority.high,
              status: AcpPlanStatus.inProgress,
            ),
            AcpPlanEntry(
              content: 'Run flutter test',
              priority: AcpPlanPriority.medium,
              status: AcpPlanStatus.pending,
            ),
          ],
        );
        final manager = FakeAcpSessionManager(sessions: [activeSession]);
        addTearDown(manager.dispose);

        await tester.pumpWidget(_wrapChat(manager));
        await tester.pumpAndSettle();

        // Active turn surfaces the floating bar with mono counter and active step.
        final bar = find.byType(AcpOngoingActivityBar);
        expect(bar, findsOneWidget);
        expect(
          find.descendant(
            of: bar,
            matching: find.textContaining('1/3 Implement task sheet'),
          ),
          findsOneWidget,
        );

        // When the turn settles to idle with no live work, the bar hides cleanly.
        manager.emit(
          AcpSessionManagerState(
            sessions: [
              activeSession.copyWith(promptStatus: AcpPromptStatus.idle),
            ],
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(AcpOngoingActivityBar), findsNothing);

        // Tasks remains reachable from the overflow menu even while idle.
        await tester.tap(findTooltip('Chat actions'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Tasks'));
        await tester.pumpAndSettle();

        expect(find.byType(AcpAgentWorkSheet), findsOneWidget);
        expect(
          find.byKey(const ValueKey('acp-task-section-counter')),
          findsOneWidget,
        );
        expect(find.text('Implement task sheet'), findsWidgets);

        // Tapping "Show in chat" closes the sheet and highlights the plan card.
        await tester.tap(find.byKey(const ValueKey('acp-task-show-in-chat')));
        await tester.pumpAndSettle();
        expect(find.byType(AcpAgentWorkSheet), findsNothing);
        expect(
          find.byKey(const ValueKey('acp-search-match-highlight')),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'embedded publishes task counter on hosted chip and opens Tasks via AcpChatActionsController',
      (tester) async {
        final session = fakeAcpSession().copyWith(
          promptStatus: AcpPromptStatus.streaming,
          plan: const [
            AcpPlanEntry(
              content: 'Step one',
              priority: AcpPlanPriority.medium,
              status: AcpPlanStatus.completed,
            ),
            AcpPlanEntry(
              content: 'Step two',
              priority: AcpPlanPriority.medium,
              status: AcpPlanStatus.inProgress,
            ),
          ],
        );
        final manager = FakeAcpSessionManager(sessions: [session]);
        final chatActions = AcpChatActionsController();
        addTearDown(() {
          chatActions.dispose();
          manager.dispose();
        });

        await tester.pumpWidget(
          _wrapChat(
            manager,
            embedded: true,
            hostsActivityInBottomBar: true,
            chatActions: chatActions,
          ),
        );
        await tester.pumpAndSettle();

        final chip = chatActions.activityChip.value;
        expect(chip, isNotNull);
        expect(chip!.counter, '1/2');
        expect(chip.counterLeads, isTrue);
        expect(chip.label, 'Step two');
        expect(chip.muted, isFalse);

        // Completing all steps while the turn stays active switches to muted all-done.
        manager.emit(
          AcpSessionManagerState(
            sessions: [
              session.copyWith(
                plan: const [
                  AcpPlanEntry(
                    content: 'Step one',
                    priority: AcpPlanPriority.medium,
                    status: AcpPlanStatus.completed,
                  ),
                  AcpPlanEntry(
                    content: 'Step two',
                    priority: AcpPlanPriority.medium,
                    status: AcpPlanStatus.completed,
                  ),
                ],
              ),
            ],
          ),
        );
        await tester.pumpAndSettle();

        final doneChip = chatActions.activityChip.value;
        expect(doneChip, isNotNull);
        expect(doneChip!.counter, '2/2');
        expect(doneChip.label, 'done');
        expect(doneChip.muted, isTrue);

        // Controller's openTasks opens the live sheet focused on tasks.
        chatActions.openTasks();
        await tester.pumpAndSettle();
        expect(find.byType(AcpAgentWorkSheet), findsOneWidget);
        expect(find.text('2/2'), findsWidgets);
      },
    );
  });
}
