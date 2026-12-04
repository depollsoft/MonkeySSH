// ignore_for_file: public_member_api_docs

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart' as p;
import 'package:monkeyssh/presentation/models/acp_timeline_mapper.dart';
import 'package:monkeyssh/presentation/widgets/acp_message_thread.dart';
import 'package:monkeyssh/presentation/widgets/acp_ongoing_activity_bar.dart';
import 'package:monkeyssh/presentation/widgets/acp_subagent_controls.dart';
import 'package:monkeyssh/presentation/widgets/acp_tool_call.dart';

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
          expect(
            find.bySemanticsLabel('Subagent, Codex, Review calc.py, Working'),
            findsOneWidget,
          );
          expect(
            find.bySemanticsLabel('Subagent, Scout, Idle'),
            findsOneWidget,
          );
        } finally {
          handle.dispose();
        }
      },
    );
  });
}
