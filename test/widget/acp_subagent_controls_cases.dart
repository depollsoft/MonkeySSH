// ignore_for_file: public_member_api_docs

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/domain/models/agent_catalog.dart';
import 'package:monkeyssh/presentation/models/acp_ongoing_activity.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart' as p;
import 'package:monkeyssh/presentation/models/acp_timeline_mapper.dart';
import 'package:monkeyssh/presentation/widgets/acp_live_tool_ticker.dart';
import 'package:monkeyssh/presentation/widgets/acp_message_thread.dart';
import 'package:monkeyssh/presentation/widgets/acp_ongoing_activity_bar.dart';
import 'package:monkeyssh/presentation/widgets/acp_subagent_controls.dart';
import 'package:monkeyssh/presentation/widgets/acp_tool_call.dart';
import 'package:monkeyssh/presentation/widgets/agent_tool_icon.dart';

import '../helpers/tooltip_finder.dart';

Widget _wrap(
  Widget child, {
  Brightness brightness = Brightness.light,
}) => MaterialApp(
  theme: brightness == Brightness.dark ? FluttyTheme.dark : FluttyTheme.light,
  home: MediaQuery(
    data: const MediaQueryData(size: Size(400, 800), disableAnimations: true),
    child: Scaffold(body: child),
  ),
);

List<p.AcpTimelineEntry> _thread(AcpChildActivity live) {
  final builder = AcpTimelineBuilder()
    ..apply(
      AcpActivityUpdate({
        'sessionUpdate': 'subagent_update',
        'sessionId': 'child',
        'title': 'probe subagent',
        'description': 'general-purpose',
      }),
    );
  final now = DateTime(2026);
  return mapAcpSessionTimeline(
    AcpSessionState(
      key: AcpSessionKey.of(
        hostId: 1,
        providerId: 'claude',
        bridgeId: 'bridge',
        acpSessionId: 'root',
      ),
      providerLabel: 'Claude',
      cwd: '/repo',
      status: AcpConnectionStatus.ready,
      createdAt: now,
      lastActivityAt: now,
      timeline: builder.snapshot(),
      childStates: {'child': live},
    ),
  );
}

AcpChildActivity _live(
  String status, {
  bool canCancel = true,
  bool stopping = false,
}) => (
  status: status,
  title: null,
  description: null,
  canCancel: canCancel,
  stopping: stopping,
);

Finder _stopButton() => find.widgetWithText(TextButton, 'Stop');

void registerWidgetAcpSubagentControlsTests() {
  group('acp subagent controls', () {
    setUp(() => FluttyTheme.debugUseSystemFonts = true);
    tearDown(() => FluttyTheme.debugUseSystemFonts = false);

    testWidgets('a subagent row offers Stop only while it can stop', (
      tester,
    ) async {
      final stops = <String>[];
      Future<void> show(AcpChildActivity live, {bool scope = true}) async {
        final thread = AcpMessageThread(entries: _thread(live));
        await tester.pumpWidget(
          _wrap(
            scope
                ? AcpSubagentActions(onStop: stops.add, child: thread)
                : thread,
          ),
        );
        await tester.pumpAndSettle();
      }

      await show(_live('running'));
      expect(find.text('probe subagent'), findsOneWidget);
      expect(find.text('general-purpose'), findsOneWidget);
      expect(find.text('Working'), findsOneWidget);
      expect(findTooltip('Stop probe subagent'), findsOneWidget);
      await tester.tap(_stopButton());
      expect(stops, ['child']);

      await show(_live('requires_action'));
      expect(_stopButton(), findsOneWidget);

      for (final live in [
        _live('running', canCancel: false),
        _live('idle'),
        _live('unknown'),
      ]) {
        await show(live);
        expect(_stopButton(), findsNothing, reason: live.status);
      }
      await show(_live('running'), scope: false);
      expect(_stopButton(), findsNothing);

      await show(_live('running', stopping: true));
      expect(_stopButton(), findsNothing);
      expect(find.text('Stopping…'), findsOneWidget);
      expect(find.text('Working'), findsOneWidget);
      await tester.tap(find.text('Stopping…'));
      expect(stops, ['child']);
    });

    testWidgets('a listed subagent stops without opening it', (tester) async {
      final stops = <String>[];
      final opened = <p.AcpSubagentTranscriptEntry>[];
      Future<void> show(AcpChildActivity live) async {
        await tester.pumpWidget(
          _wrap(
            Align(
              alignment: Alignment.bottomCenter,
              child: AcpOngoingActivityBar(
                key: UniqueKey(),
                items: const [],
                agents: _thread(live)
                    .whereType<p.AcpSubagentTranscriptEntry>()
                    .toList(),
                onOpenAgent: opened.add,
                onSelect: (_) {},
                onStop: stops.add,
                maxDetailHeight: 300,
              ),
            ),
            brightness: Brightness.dark,
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('1 subagent'));
        await tester.pumpAndSettle();
      }

      await show(_live('running'));
      expect(find.text('probe subagent'), findsOneWidget);
      expect(find.text('general-purpose'), findsOneWidget);
      expect(findTooltip('Stop probe subagent'), findsOneWidget);
      await tester.tap(_stopButton());
      await tester.pumpAndSettle();
      expect(stops, ['child']);
      expect(opened, isEmpty);

      await show(_live('running', canCancel: false));
      expect(_stopButton(), findsNothing);

      await show(_live('running', stopping: true));
      expect(_stopButton(), findsNothing);
      expect(find.text('Stopping…'), findsOneWidget);
    });

    testWidgets('session links lead with the name and open only subagents', (
      tester,
    ) async {
      final opened = <String>[];
      await tester.pumpWidget(
        _wrap(
          AcpSubagentActions(
            onOpen: opened.add,
            child: AcpToolCallView(
              toolCall: p.AcpToolCall(
                id: 'send',
                title: 'SendMessage',
                status: p.AcpToolStatus.completed,
                sessionLinks: const [
                  p.AcpSessionLink(
                    sessionId: 'child-id',
                    title: 'probe subagent',
                    role: 'general-purpose',
                    liveState: 'running',
                    isSubagent: true,
                  ),
                  p.AcpSessionLink(
                    sessionId: 'role-id',
                    title: 'Explore',
                    liveState: 'idle',
                    isSubagent: true,
                  ),
                  p.AcpSessionLink(sessionId: 'bare-id', isSubagent: true),
                  p.AcpSessionLink(sessionId: 'root', title: 'Main agent'),
                  p.AcpSessionLink(sessionId: 'stranger-id'),
                ],
              ),
            ),
          ),
          brightness: Brightness.dark,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('probe subagent'), findsOneWidget);
      expect(find.text('Subagent · general-purpose · Working'), findsOneWidget);
      expect(find.text('Explore'), findsOneWidget);
      expect(find.text('Subagent · Idle'), findsOneWidget);
      expect(find.text('Subagent'), findsOneWidget);
      expect(find.text('Main agent', findRichText: true), findsOneWidget);
      expect(
        find.text('Session · stranger-id', findRichText: true),
        findsOneWidget,
      );
      for (final id in ['child-id', 'role-id', 'bare-id', 'root']) {
        expect(find.textContaining(id, findRichText: true), findsNothing);
      }

      await tester.tap(find.text('probe subagent'));
      await tester.tap(find.text('Subagent'));
      await tester.tap(find.text('Main agent', findRichText: true));
      await tester.tap(find.text('Session · stranger-id', findRichText: true));
      expect(opened, ['child-id', 'bare-id']);
    });

    testWidgets(
      'subagent list shows summaries alongside titles and in semantics',
      (tester) async {
        final handle = tester.ensureSemantics();
        try {
          final builder = AcpTimelineBuilder()
            ..apply(
              AcpActivityUpdate({
                'sessionUpdate': 'subagent_update',
                'sessionId': 'codex-1',
                'title': 'Codex',
                'description': 'Review calc.py',
              }),
            )
            ..apply(
              AcpActivityUpdate({
                'sessionUpdate': 'subagent_update',
                'sessionId': 'dup-1',
                'title': 'Scout',
                'description': 'Scout',
              }),
            );
          final now = DateTime(2026);
          final session = AcpSessionState(
            key: AcpSessionKey.of(
              hostId: 1,
              providerId: 'claude',
              bridgeId: 'bridge',
              acpSessionId: 'root',
            ),
            providerLabel: 'Claude',
            cwd: '/repo',
            status: AcpConnectionStatus.ready,
            createdAt: now,
            lastActivityAt: now,
            timeline: builder.snapshot(),
            childStates: {
              'codex-1': _live('running', canCancel: false),
              'dup-1': _live('idle', canCancel: false),
              'trimmed-1': (
                status: 'running',
                title: 'Pi',
                description: 'Check regression tests',
                canCancel: false,
                stopping: false,
              ),
            },
          );
          final agents = acpSessionSubagents(
            session,
            mapAcpSessionTimeline(session),
          );
          await tester.pumpWidget(
            _wrap(
              Align(
                alignment: Alignment.bottomCenter,
                child: AcpOngoingActivityBar(
                  items: const [],
                  agents: agents,
                  onOpenAgent: (_) {},
                  onSelect: (_) {},
                  maxDetailHeight: 300,
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          await tester.tap(find.text('3 subagents'));
          await tester.pumpAndSettle();

          expect(find.text('Codex'), findsOneWidget);
          expect(find.text('Review calc.py'), findsOneWidget);
          expect(find.text('Pi'), findsOneWidget);
          expect(find.text('Check regression tests'), findsOneWidget);
          expect(find.text('Scout'), findsOneWidget);
          expect(find.text('Claude'), findsNWidgets(3));
          expect(
            find.bySemanticsLabel(
              'Subagent, Codex, Claude, Review calc.py, Working',
            ),
            findsOneWidget,
          );
          expect(
            find.bySemanticsLabel('Subagent, Scout, Claude, Idle'),
            findsOneWidget,
          );
        } finally {
          handle.dispose();
        }
      },
    );

    testWidgets(
      'subagent panel nests subtasks and child subagents beneath their '
      'owning agent without duplicating tickers or owner names',
      (tester) async {
        final now = DateTime(2026, 12, 5, 7, 34);
        final builder = AcpTimelineBuilder()
          ..apply(
            AcpActivityUpdate({
              'sessionUpdate': 'subagent_update',
              'sessionId': 'claude',
              'title': 'Claude Agent · Review PR #1141',
            }),
          )
          ..apply(
            AcpToolCallUpdate.fromJson({
              'sessionUpdate': 'tool_call',
              'toolCallId': 'posix',
              'title': 'cd /Users/depoll/Code/MonkeySSH && rg posix',
              'kind': 'execute',
              'status': 'pending',
              'rawInput': {
                'description': 'Locate POSIX helper functions',
                'command': 'cd /Users/depoll/Code/MonkeySSH && rg posix',
              },
            }),
            childSessionId: 'claude',
          )
          ..apply(
            AcpActivityUpdate({
              'sessionUpdate': 'subagent_update',
              'sessionId': 'verifier',
              'title': 'Verifier',
            }),
            childSessionId: 'claude',
          )
          ..apply(
            AcpToolCallUpdate.fromJson({
              'sessionUpdate': 'tool_call',
              'toolCallId': 'check',
              'title': 'Run regression suite',
              'kind': 'execute',
              'status': 'in_progress',
            }),
            childSessionId: 'verifier',
          )
          ..apply(
            AcpActivityUpdate({
              'sessionUpdate': 'subagent_update',
              'sessionId': 'codex',
              'title': 'Codex · Review PR #1141',
            }),
          );
        final session = AcpSessionState(
          key: AcpSessionKey.of(
            hostId: 1,
            providerId: 'claude',
            bridgeId: 'bridge',
            acpSessionId: 'root',
          ),
          providerLabel: 'Claude',
          cwd: '/repo',
          status: AcpConnectionStatus.ready,
          createdAt: now,
          lastActivityAt: now,
          timeline: builder.snapshot(),
          childStates: {
            'claude': _live('running'),
            'verifier': _live('running'),
            'codex': _live('running'),
          },
          liveTools: {
            acpScopedToolId('claude', 'posix'): AcpLiveTool(
              sessionId: 'claude',
              status: 'pending',
              title: 'Locate POSIX helper functions',
            ),
            acpScopedToolId('verifier', 'check'): AcpLiveTool(
              sessionId: 'verifier',
              status: 'in_progress',
              title: 'Run regression suite',
            ),
          },
        );
        final entries = mapAcpSessionTimeline(session);
        final agents = acpSessionSubagents(session, entries);
        final items = acpOngoingActivity(session, entries, const []);
        final openedAgents = <String>[];
        final selectedTargets = <AcpActivityTarget>[];
        final stopped = <String>[];

        await tester.pumpWidget(
          _wrap(
            AcpOngoingActivityList(
              items: items,
              agents: agents,
              onOpenAgent: (agent) => openedAgents.add(agent.title),
              onSelect: selectedTargets.add,
              onStop: stopped.add,
            ),
            brightness: Brightness.dark,
          ),
        );
        await tester.pumpAndSettle();

        final claudeRect = tester.getRect(
          find.text('Claude Agent\u00A0· Review PR #1141'),
        );
        final posixRect = tester.getRect(
          find.text('Locate POSIX helper functions'),
        );
        final verifierRect = tester.getRect(find.text('Verifier'));
        final checkRect = tester.getRect(find.text('Run regression suite'));
        final codexRect = tester.getRect(
          find.text('Codex\u00A0· Review PR #1141'),
        );

        // Subtasks and nested child subagent sit directly beneath Claude Agent
        // and above sibling Codex, with progressive horizontal indentation.
        expect(posixRect.top, greaterThan(claudeRect.bottom));
        expect(verifierRect.top, greaterThan(posixRect.bottom));
        expect(checkRect.top, greaterThan(verifierRect.bottom));
        expect(codexRect.top, greaterThan(checkRect.bottom));
        expect(posixRect.left, greaterThan(claudeRect.left));
        expect(verifierRect.left, greaterThan(claudeRect.left));
        expect(checkRect.left, greaterThan(verifierRect.left));
        expect(codexRect.left, moreOrLessEquals(claudeRect.left));

        // Every row's trailing chevron aligns on one vertical rail, whether or
        // not the row has a Stop button or is nested.
        final chevronCenters = [
          for (final element in find.byIcon(Icons.chevron_right).evaluate())
            tester.getCenter(find.byElementPredicate((e) => e == element)).dx,
        ];
        expect(chevronCenters, hasLength(5));
        for (final x in chevronCenters.skip(1)) {
          expect(x, moreOrLessEquals(chevronCenters.first, epsilon: 0.5));
        }

        // Stop text and status-only labels share the same right-hand column,
        // and Stop keeps a 48dp padded hit target on Android.
        final stopRight = tester.getRect(find.text('Stop').first).right;
        final queuedRight = tester.getRect(find.text('Queued')).right;
        expect(stopRight, moreOrLessEquals(queuedRight, epsilon: 1.5));
        expect(
          tester.getSize(_stopButton().first).height,
          greaterThanOrEqualTo(48),
        );

        // No duplicate inline ticker and no redundant parent-name subtitle.
        expect(find.byType(AcpLiveToolTicker), findsNothing);
        expect(
          find.textContaining('Claude Agent · Review PR #1141 · Queued'),
          findsNothing,
        );
        expect(
          find.text('cd /Users/depoll/Code/MonkeySSH && rg posix'),
          findsOneWidget,
        );
        expect(find.text('Queued'), findsOneWidget);
        expect(find.text('Running'), findsOneWidget);

        // Tapping a nested subtask selects its target; tapping a nested agent
        // opens that agent.
        await tester.tap(find.text('Locate POSIX helper functions'));
        await tester.pumpAndSettle();
        expect(selectedTargets, hasLength(1));

        await tester.tap(find.text('Verifier'));
        await tester.pumpAndSettle();
        expect(openedAgents, ['Verifier']);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'nested subagent panel stacks title, subtitle, then status cleanly at '
      'large text scale and keeps light-theme AA contrast',
      (tester) async {
        final now = DateTime(2026, 12, 5, 7, 34);
        final builder = AcpTimelineBuilder()
          ..apply(
            AcpActivityUpdate({
              'sessionUpdate': 'subagent_update',
              'sessionId': 'claude',
              'title': 'Claude Agent · Review PR #1141',
              'description': 'Audit push and tests',
            }),
          )
          ..apply(
            AcpToolCallUpdate.fromJson({
              'sessionUpdate': 'tool_call',
              'toolCallId': 'posix',
              'title': 'cd /Users/depoll/Code/MonkeySSH && go test -race ./...',
              'kind': 'execute',
              'status': 'pending',
              'rawInput': {
                'description': 'Locate POSIX helper functions',
                'command':
                    'cd /Users/depoll/Code/MonkeySSH && go test -race ./...',
              },
            }),
            childSessionId: 'claude',
          );
        final session = AcpSessionState(
          key: AcpSessionKey.of(
            hostId: 1,
            providerId: 'claude',
            bridgeId: 'bridge',
            acpSessionId: 'root',
          ),
          providerLabel: 'Claude',
          cwd: '/repo',
          status: AcpConnectionStatus.ready,
          createdAt: now,
          lastActivityAt: now,
          timeline: builder.snapshot(),
          childStates: const {
            'claude': (
              status: 'running',
              title: 'Claude Agent · Review PR #1141',
              description: 'Audit push and tests',
              canCancel: true,
              stopping: false,
            ),
          },
          liveTools: {
            acpScopedToolId('claude', 'posix'): AcpLiveTool(
              sessionId: 'claude',
              status: 'pending',
              title: 'Locate POSIX helper functions',
            ),
          },
        );
        final entries = mapAcpSessionTimeline(session);
        final items = acpOngoingActivity(session, entries, const []);
        final agents = acpSessionSubagents(session, entries);
        final summary = resolveAcpOngoingActivitySummary(
          items: items,
          agents: agents,
        )!;
        final sheetSurface = FluttyTheme.light.colorScheme.surface;
        await tester.pumpWidget(
          MaterialApp(
            theme: FluttyTheme.light,
            home: MediaQuery(
              data: const MediaQueryData(
                size: Size(320, 640),
                textScaler: TextScaler.linear(1.35),
                disableAnimations: true,
              ),
              child: Scaffold(
                backgroundColor: sheetSurface,
                body: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    AcpOngoingActivitySheetHeader(
                      summary: summary,
                      surfaceColor: sheetSurface,
                    ),
                    Flexible(
                      child: AcpOngoingActivityList(
                        items: items,
                        agents: agents,
                        surfaceColor: sheetSurface,
                        onOpenAgent: (_) {},
                        onSelect: (_) {},
                        onStop: (_) {},
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        // Uniform stack order (title -> subtitle -> status) at both levels.
        final agentTitle = tester.getRect(
          find.text('Claude Agent\u00A0· Review PR #1141'),
        );
        final agentDesc = tester.getRect(find.text('Audit push and tests'));
        final agentStatus = tester.getRect(find.text('Working'));
        expect(agentDesc.top, greaterThanOrEqualTo(agentTitle.bottom - 1));
        expect(agentStatus.top, greaterThanOrEqualTo(agentDesc.bottom - 1));

        final taskTitle = tester.getRect(
          find.text('Locate POSIX helper functions'),
        );
        final truncatedCmdFinder = find.byWidgetPredicate(
          (w) => w is Text && (w.data?.startsWith('cd /Users/') ?? false),
        );
        final truncatedText = tester.widget<Text>(truncatedCmdFinder).data!;
        expect(truncatedText, endsWith('…'));
        expect(truncatedText.endsWith(' …'), isFalse);
        expect(truncatedText.endsWith('-…'), isFalse);
        final taskSub = tester.getRect(truncatedCmdFinder);
        final taskStatus = tester.getRect(find.text('Queued'));
        expect(taskSub.top, greaterThanOrEqualTo(taskTitle.bottom - 1));
        expect(taskStatus.top, greaterThanOrEqualTo(taskSub.bottom - 1));

        // Stop button and header icon meet WCAG AA (4.5:1) on light surface.
        double contrastRatio(Color a, Color b) {
          final l1 = a.computeLuminance();
          final l2 = b.computeLuminance();
          final hi = l1 > l2 ? l1 : l2;
          final lo = l1 > l2 ? l2 : l1;
          return (hi + 0.05) / (lo + 0.05);
        }

        final stopButton = tester.widget<TextButton>(find.byType(TextButton));
        final stopColor = stopButton.style!.foregroundColor!.resolve(const {})!;
        expect(
          contrastRatio(stopColor, sheetSurface),
          greaterThanOrEqualTo(4.5),
        );

        final headerIcon = tester.widget<Icon>(
          find.descendant(
            of: find.byType(AcpOngoingActivitySheetHeader),
            matching: find.byType(Icon),
          ),
        );
        expect(
          contrastRatio(headerIcon.color!, sheetSurface),
          greaterThanOrEqualTo(4.5),
        );
      },
    );

    testWidgets(
      'reordering subagents during dwell keeps still-dwelling tools hidden',
      (tester) async {
        p.AcpSubagentTranscriptEntry makeAgent(
          String id,
          String title, {
          String statusLabel = 'Working',
        }) => p.AcpSubagentTranscriptEntry(
          id: 'sub-$id',
          launchToolCallId: acpChildGroup(id),
          sessionId: id,
          owner: p.AcpStatusEntry(
            id: 'owner-$id',
            message: title,
            subagentStatus: statusLabel,
          ),
          entries: const [],
        );

        Future<void> render({
          required List<AcpOngoingItem> items,
          required List<p.AcpSubagentTranscriptEntry> agents,
        }) => tester.pumpWidget(
          _wrap(
            AcpOngoingActivityList(
              items: items,
              agents: agents,
              onOpenAgent: (_) {},
              onSelect: (_) {},
              onStop: (_) {},
            ),
          ),
        );

        final alpha = makeAgent('alpha', 'Alpha agent');
        final beta = makeAgent('beta', 'Beta agent');

        // Initial mount with both agents idle on tools.
        await render(items: const [], agents: [alpha, beta]);
        await tester.pump();

        // Start a brand-new foreground tool on Alpha so it enters dwell.
        final dwellingTool = AcpOngoingItem(
          AcpActivityKind.tool,
          AcpActivityPhase.running,
          'Run focused tests',
          'Alpha agent · Running',
          const AcpActivityEntryTarget(0, 'alpha:tool-1'),
          ownerGroupId: acpChildGroup('alpha'),
          startedAt: DateTime.now(),
        );
        await render(items: [dwellingTool], agents: [alpha, beta]);
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.text('Run focused tests'), findsNothing);

        // Insert a root decision ahead of the agents (shifts Alpha 0 -> 1).
        const rootDecision = AcpOngoingItem(
          AcpActivityKind.decision,
          AcpActivityPhase.needsInput,
          'Approve deploy',
          'Permission',
          AcpActivityRequestTarget('root-perm'),
        );
        await render(
          items: [rootDecision, dwellingTool],
          agents: [alpha, beta],
        );
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.text('Approve deploy'), findsOneWidget);
        expect(find.text('Run focused tests'), findsNothing);

        // Promote Beta for input ahead of Alpha (shifts Alpha 1 -> 2).
        final betaDecision = AcpOngoingItem(
          AcpActivityKind.decision,
          AcpActivityPhase.needsInput,
          'Confirm write',
          'Permission',
          const AcpActivityRequestTarget('beta-perm'),
          ownerGroupId: acpChildGroup('beta'),
        );
        await render(
          items: [rootDecision, dwellingTool, betaDecision],
          agents: [
            alpha,
            makeAgent('beta', 'Beta agent', statusLabel: 'Needs input'),
          ],
        );
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.text('Confirm write'), findsOneWidget);
        expect(find.text('Run focused tests'), findsNothing);

        // Once the original dwell finishes, Alpha's tool appears cleanly.
        await tester.pump(kAcpLiveToolTickerAppearDelay);
        await tester.pump(const Duration(milliseconds: 160));
        expect(find.text('Run focused tests'), findsOneWidget);
      },
    );

    testWidgets(
      'queued foreground tools share the dwell lifecycle across pending to '
      'running transitions',
      (tester) async {
        final alpha = p.AcpSubagentTranscriptEntry(
          id: 'sub-alpha',
          launchToolCallId: acpChildGroup('alpha'),
          sessionId: 'alpha',
          owner: const p.AcpStatusEntry(
            id: 'owner-alpha',
            message: 'Alpha agent',
            subagentStatus: 'Working',
          ),
          entries: const [],
        );

        Future<void> render(List<AcpOngoingItem> items) => tester.pumpWidget(
          _wrap(
            AcpOngoingActivityList(
              items: items,
              agents: [alpha],
              onOpenAgent: (_) {},
              onSelect: (_) {},
              onStop: (_) {},
            ),
          ),
        );

        await render(const []);
        await tester.pump();

        // Arrive as pending (queued): must dwell rather than flashing in.
        final startedAt = DateTime.now();
        await render([
          AcpOngoingItem(
            AcpActivityKind.tool,
            AcpActivityPhase.queued,
            'Inspect diff',
            'Alpha agent · Queued',
            const AcpActivityEntryTarget(0, 'alpha:tool-q'),
            ownerGroupId: acpChildGroup('alpha'),
            startedAt: startedAt,
          ),
        ]);
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.text('Inspect diff'), findsNothing);

        // Promote to running within 400ms: stays hidden without bouncing.
        await render([
          AcpOngoingItem(
            AcpActivityKind.tool,
            AcpActivityPhase.running,
            'Inspect diff',
            'Alpha agent · Running',
            const AcpActivityEntryTarget(0, 'alpha:tool-q'),
            ownerGroupId: acpChildGroup('alpha'),
            startedAt: startedAt,
          ),
        ]);
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.text('Inspect diff'), findsNothing);

        // Appears once after the dwell window elapses.
        await tester.pump(kAcpLiveToolTickerAppearDelay);
        await tester.pump(const Duration(milliseconds: 160));
        expect(find.text('Inspect diff'), findsOneWidget);
        expect(find.text('Running'), findsOneWidget);
      },
    );

    testWidgets(
      'completed running tool does not reappear after remaining background '
      'work finishes',
      (tester) async {
        final alpha = p.AcpSubagentTranscriptEntry(
          id: 'sub-alpha',
          launchToolCallId: acpChildGroup('alpha'),
          sessionId: 'alpha',
          owner: const p.AcpStatusEntry(
            id: 'owner-alpha',
            message: 'Alpha agent',
            subagentStatus: 'Working',
          ),
          entries: const [],
        );
        final runningTool = AcpOngoingItem(
          AcpActivityKind.tool,
          AcpActivityPhase.running,
          'Run linter',
          'Alpha agent · Running',
          const AcpActivityEntryTarget(0, 'alpha:lint'),
          ownerGroupId: acpChildGroup('alpha'),
          startedAt: DateTime.now().subtract(const Duration(seconds: 2)),
        );
        final watchItem = AcpOngoingItem(
          AcpActivityKind.watch,
          AcpActivityPhase.waiting,
          'Watching CI checks',
          'Alpha agent · Watching',
          const AcpActivityEntryTarget(0, 'alpha:watch'),
          ownerGroupId: acpChildGroup('alpha'),
          subtitle: 'Until stopped',
        );

        Future<void> render(List<AcpOngoingItem> items) => tester.pumpWidget(
          _wrap(
            AcpOngoingActivityList(
              items: items,
              agents: [alpha],
              onOpenAgent: (_) {},
              onSelect: (_) {},
              onStop: (_) {},
            ),
          ),
        );

        // Mount with both an active tool and an ongoing watch.
        await render([runningTool, watchItem]);
        await tester.pump();
        expect(find.text('Run linter'), findsOneWidget);
        expect(find.text('Watching CI checks'), findsOneWidget);

        // Running tool finishes while the watch remains.
        await render([watchItem]);
        await tester.pump();
        expect(find.text('Run linter'), findsNothing);
        expect(find.text('Watching CI checks'), findsOneWidget);

        // Watch later finishes while Alpha is still working: the already
        // completed tool must not reappear during a grace interval.
        await render(const []);
        await tester.pump(const Duration(milliseconds: 50));
        expect(find.text('Run linter'), findsNothing);
        expect(find.text('Watching CI checks'), findsNothing);
        await tester.pump(kAcpLiveToolTickerHideDelay);
        expect(find.text('Run linter'), findsNothing);
      },
    );

    testWidgets(
      'single-line nested subtask and compact subagent without Stop keep 48dp '
      'hit targets',
      (tester) async {
        final parent = p.AcpSubagentTranscriptEntry(
          id: 'sub-parent',
          launchToolCallId: acpChildGroup('parent'),
          sessionId: 'parent',
          owner: const p.AcpStatusEntry(
            id: 'owner-parent',
            message: 'Parent agent',
            subagentStatus: 'Working',
          ),
          entries: const [],
        );
        final childAgent = p.AcpSubagentTranscriptEntry(
          id: 'sub-child',
          launchToolCallId: acpChildGroup('child'),
          parentToolCallId: acpChildGroup('parent'),
          sessionId: 'child',
          owner: const p.AcpStatusEntry(
            id: 'owner-child',
            message: 'Compact child',
            subagentStatus: 'Working',
          ),
          entries: const [],
        );
        final subtask = AcpOngoingItem(
          AcpActivityKind.tool,
          AcpActivityPhase.running,
          'Run checks',
          'Parent agent · Running',
          const AcpActivityEntryTarget(0, 'parent:tool-1'),
          ownerGroupId: acpChildGroup('parent'),
        );

        await tester.pumpWidget(
          _wrap(
            AcpOngoingActivityList(
              items: [subtask],
              agents: [parent, childAgent],
              onOpenAgent: (_) {},
              onSelect: (_) {},
            ),
          ),
        );
        await tester.pump();

        final subtaskInkWell = find.ancestor(
          of: find.text('Run checks'),
          matching: find.byType(InkWell),
        );
        final childInkWell = find.ancestor(
          of: find.text('Compact child'),
          matching: find.byType(InkWell),
        );
        expect(
          tester.getSize(subtaskInkWell.first).height,
          greaterThanOrEqualTo(48),
        );
        expect(
          tester.getSize(childInkWell.first).height,
          greaterThanOrEqualTo(48),
        );
      },
    );

    testWidgets(
      'scroll cues exclude bottom safe-area inset so rows extending below the '
      'safe boundary still reveal scroll affordances',
      (tester) async {
        final parent = p.AcpSubagentTranscriptEntry(
          id: 'sub-parent',
          launchToolCallId: acpChildGroup('parent'),
          sessionId: 'parent',
          owner: const p.AcpStatusEntry(
            id: 'owner-parent',
            message: 'Parent agent',
            subagentStatus: 'Working',
          ),
          entries: const [],
        );
        final items = [
          for (var i = 1; i <= 3; i++)
            AcpOngoingItem(
              AcpActivityKind.tool,
              AcpActivityPhase.running,
              'Nested task $i',
              'Parent agent · Running',
              AcpActivityEntryTarget(i, 'parent:tool-$i'),
              ownerGroupId: acpChildGroup('parent'),
            ),
        ];

        const safeBottom = 34.0;
        const bottomPad = FluttyTheme.spacingSm + safeBottom;

        Future<void> pumpWithMaxHeight(double maxHeight) async {
          await tester.pumpWidget(
            MaterialApp(
              theme: FluttyTheme.light,
              home: MediaQuery(
                data: const MediaQueryData(
                  size: Size(390, 844),
                  padding: EdgeInsets.only(bottom: safeBottom),
                  disableAnimations: true,
                ),
                child: Scaffold(
                  body: Align(
                    alignment: Alignment.bottomCenter,
                    child: AcpOngoingActivityList(
                      items: items,
                      agents: [parent],
                      maxHeight: maxHeight,
                      padding: const EdgeInsets.fromLTRB(6, 4, 6, bottomPad),
                      onOpenAgent: (_) {},
                      onSelect: (_) {},
                    ),
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          await tester.pump();
        }

        Finder fadeFinder() => find.byWidgetPredicate(
          (widget) =>
              widget is DecoratedBox &&
              widget.decoration is BoxDecoration &&
              (widget.decoration as BoxDecoration).gradient is LinearGradient,
        );

        // 4 rows (48dp each) + 4dp top padding = 196dp content height.
        // At maxHeight 206, the safe boundary is 206 - 34 = 172, so rows
        // extend 24dp below the safe boundary (maxScrollExtent = 32 > 20).
        await pumpWithMaxHeight(206);
        expect(
          tester.widget<Scrollbar>(find.byType(Scrollbar)).thumbVisibility,
          isTrue,
        );
        expect(fadeFinder(), findsOneWidget);

        // At maxHeight 230, the safe boundary is 230 - 34 = 196, so rows fit
        // cleanly above the safe area (maxScrollExtent = 8 <= 20).
        await pumpWithMaxHeight(230);
        expect(
          tester.widget<Scrollbar>(find.byType(Scrollbar)).thumbVisibility,
          isFalse,
        );
        expect(fadeFinder(), findsNothing);
      },
    );

    testWidgets(
      'subagent rows in the list show agent, model, and brand icon and '
      'deduplicate handoff title prefixes',
      (tester) async {
        final handle = tester.ensureSemantics();
        try {
          final now = DateTime(2026);
          final builder = AcpTimelineBuilder()
            ..apply(
              AcpActivityUpdate({
                'sessionUpdate': 'subagent_update',
                'sessionId': 'native-1',
                'title': 'Explore auth flow',
                'description': 'general-purpose',
              }),
            )
            ..apply(
              AcpActivityUpdate({
                'sessionUpdate': 'subagent_update',
                'sessionId': 'handoff-12345678-t1',
                'title': 'Codex · Review calc.py',
                '_meta': {
                  'monkeyssh': {
                    'agent': 'Codex',
                    'agentId': 'codex',
                    'providerId': AcpBuiltinProviderIds.codex,
                    'model': 'GPT-5.4',
                  },
                },
              }),
            );
          final session = AcpSessionState(
            key: AcpSessionKey.of(
              hostId: 1,
              providerId: AcpBuiltinProviderIds.claudeAgent,
              bridgeId: 'bridge',
              acpSessionId: 'root',
            ),
            providerLabel: 'Claude Code',
            cwd: '/repo',
            status: AcpConnectionStatus.ready,
            createdAt: now,
            lastActivityAt: now,
            modelState: const AcpModelState(
              currentModelId: 'claude-opus-4-6',
              availableModels: [
                AcpModelInfo(id: 'claude-opus-4-6', name: 'Claude Opus 4.6'),
              ],
            ),
            timeline: builder.snapshot(),
            childStates: {
              'native-1': _live('running', canCancel: false),
              'handoff-12345678-t1': _live('running'),
            },
          );
          final entries = mapAcpSessionTimeline(session);
          final agents = acpSessionSubagents(session, entries);

          await tester.pumpWidget(
            _wrap(
              AcpOngoingActivityList(
                items: const [],
                agents: agents,
                onOpenAgent: (_) {},
                onSelect: (_) {},
                onStop: (_) {},
              ),
              brightness: Brightness.dark,
            ),
          );
          await tester.pumpAndSettle();

          expect(find.text('Explore auth flow'), findsOneWidget);
          expect(find.text('Claude Code · Claude Opus 4.6'), findsOneWidget);
          expect(find.text('general-purpose'), findsOneWidget);
          // Handoff row strips the redundant "Codex · " title prefix because
          // "Codex · GPT-5.4" is shown directly underneath.
          expect(find.text('Review calc.py'), findsOneWidget);
          expect(find.text('Codex · GPT-5.4'), findsOneWidget);
          expect(find.byType(AgentToolIcon), findsNWidgets(2));
          expect(
            find.bySemanticsLabel(
              'Subagent, Review calc.py, Codex, GPT-5.4, Working',
            ),
            findsOneWidget,
          );
          expect(tester.takeException(), isNull);
        } finally {
          handle.dispose();
        }
      },
    );
  });
}
