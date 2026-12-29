import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/domain/models/agent_catalog.dart';
import 'package:monkeyssh/domain/models/tmux_state.dart';
import 'package:monkeyssh/domain/services/agent_session_discovery_service.dart';
import 'package:monkeyssh/presentation/models/acp_resumable_sessions.dart';
import 'package:monkeyssh/presentation/widgets/ai_session_picker.dart';

Widget _wrap(Widget child) => MaterialApp(home: Scaffold(body: child));

/// Registers tests from ai_session_picker_test.dart.
void registerWidgetAiSessionPickerTests() {
  group('ai_session_picker', () {
    test('Pi subtitle identifies the session directory or named subtree', () {
      const session = ToolSessionInfo(
        toolName: 'Pi',
        sessionId: 'pi-session',
        summary: 'Fix discovery',
        workingDirectory: '/Users/demo/.local/share/pi-worktrees/named-subtree',
      );

      expect(aiSessionSubtitle(session), '…/named-subtree');
      expect(
        aiSessionSubtitle(
          const ToolSessionInfo(
            toolName: 'Codex',
            sessionId: 'codex',
            summary: 'Only a title',
          ),
        ),
        'Codex',
      );
    });

    test('subtitle gives recency as a time, then as a date', () {
      final now = DateTime.now();
      ToolSessionInfo used(Duration ago) => ToolSessionInfo(
        toolName: 'Codex',
        sessionId: 'codex',
        summary: 'Fix discovery',
        workingDirectory: '/srv/app',
        lastActive: now.subtract(ago),
      );
      final old = now.subtract(const Duration(days: 400));
      const months = [
        'Jan',
        'Feb',
        'Mar',
        'Apr',
        'May',
        'Jun',
        'Jul',
        'Aug',
        'Sep',
        'Oct',
        'Nov',
        'Dec',
      ];

      expect(
        aiSessionSubtitle(used(const Duration(hours: 3))),
        '…/app · 3h ago',
      );
      expect(
        aiSessionSubtitle(used(const Duration(days: 400))),
        '…/app · ${months[old.month - 1]} ${old.day}, ${old.year}',
      );
    });

    test('an untitled session is told apart by the start of its id', () {
      expect(
        aiSessionSubtitle(
          const ToolSessionInfo(
            toolName: 'Codex',
            sessionId: '3f9a1c2e-77aa-4c10',
            workingDirectory: '/srv/app',
          ),
        ),
        '…/app · 3f9a1c2e',
      );
      expect(
        aiSessionSubtitle(
          const ToolSessionInfo(toolName: 'Codex', sessionId: 'codex'),
        ),
        'codex',
      );
    });

    group('AiSessionProviderEntry', () {
      test('keeps provider availability visible while refreshing', () {
        const entry = AiSessionProviderEntry(
          toolName: 'Codex',
          hasSessions: true,
          wasAttempted: true,
          hasFailure: false,
          isLoading: true,
        );

        expect(entry.statusLabel, 'Recent sessions available');
        expect(entry.compactStatusLabel, 'ready');
        expect(entry.resolvedTool, AgentLaunchTool.codex);
      });

      test('resolves explicit tool ahead of toolName label', () {
        const entry = AiSessionProviderEntry(
          toolName: 'Custom label',
          tool: AgentLaunchTool.cursorAgent,
          hasSessions: false,
          wasAttempted: false,
          hasFailure: false,
          isLoading: false,
        );
        expect(entry.resolvedTool, AgentLaunchTool.cursorAgent);
      });
    });

    group('AiSessionProviderList', () {
      testWidgets('accepts typed tools and populates provider.tool', (
        tester,
      ) async {
        final seen = <AiSessionProviderEntry>[];
        await tester.pumpWidget(
          _wrap(
            AiSessionProviderList(
              tools: const [AgentLaunchTool.cursorAgent],
              loadSessions: (_) =>
                  const Stream<DiscoveredSessionsResult>.empty(),
              itemBuilder: (context, provider) {
                seen.add(provider);
                return Text(provider.toolName);
              },
            ),
          ),
        );
        await tester.pump();
        expect(find.text('Cursor Agent'), findsOneWidget);
        expect(seen.last.tool, AgentLaunchTool.cursorAgent);
        expect(seen.last.resolvedTool, AgentLaunchTool.cursorAgent);
      });
      testWidgets('live updates provider rows in place', (tester) async {
        final controller = StreamController<DiscoveredSessionsResult>();
        var loadCount = 0;
        addTearDown(() async {
          if (!controller.isClosed) {
            await controller.close();
          }
        });

        await tester.pumpWidget(
          _wrap(
            AiSessionProviderList(
              orderedTools: const ['Claude Code', 'Codex'],
              loadSessions: (_) {
                loadCount += 1;
                return controller.stream;
              },
              itemBuilder: (context, provider) => Text(
                '${provider.toolName}|${provider.compactStatusLabel}|'
                '${provider.isLoading ? 'loading' : 'idle'}|'
                '${provider.hasFailure ? 'error' : 'ok'}',
              ),
            ),
          ),
        );

        expect(find.text('Claude Code|loading|loading|ok'), findsOneWidget);
        expect(find.text('Codex|loading|loading|ok'), findsOneWidget);
        expect(loadCount, 1);

        controller.add(
          DiscoveredSessionsResult(
            sessions: const <ToolSessionInfo>[
              ToolSessionInfo(
                toolName: 'Codex',
                sessionId: 'session-1',
                summary: 'Fix the tmux menu refresh',
              ),
            ],
            attemptedTools: const <String>{'Codex'},
          ),
        );
        await tester.pump();

        expect(find.text('Codex|ready|idle|ok'), findsOneWidget);
        expect(find.text('Claude Code|loading|loading|ok'), findsOneWidget);

        controller.add(
          DiscoveredSessionsResult(
            sessions: const <ToolSessionInfo>[],
            attemptedTools: const <String>{'Claude Code'},
          ),
        );
        await tester.pump();
        await tester.pump();

        expect(find.text('Claude Code|no recent|idle|ok'), findsOneWidget);
      });

      testWidgets('keeps the visible provider order stable', (tester) async {
        final controller = StreamController<DiscoveredSessionsResult>();
        addTearDown(() async {
          if (!controller.isClosed) {
            await controller.close();
          }
        });

        var orderedTools = const ['Claude Code', 'Codex'];

        await tester.pumpWidget(
          _wrap(
            StatefulBuilder(
              builder: (context, setState) => Column(
                children: [
                  TextButton(
                    onPressed: () {
                      setState(() {
                        orderedTools = const ['Codex', 'Claude Code'];
                      });
                    },
                    child: const Text('Reorder'),
                  ),
                  AiSessionProviderList(
                    orderedTools: orderedTools,
                    loadSessions: (_) => controller.stream,
                    itemBuilder: (context, provider) => Text(
                      provider.toolName,
                      key: ValueKey<String>(provider.toolName),
                    ),
                  ),
                ],
              ),
            ),
          ),
        );

        final claudeBefore = tester.getTopLeft(
          find.byKey(const ValueKey<String>('Claude Code')),
        );
        final codexBefore = tester.getTopLeft(
          find.byKey(const ValueKey<String>('Codex')),
        );
        expect(claudeBefore.dy, lessThan(codexBefore.dy));

        await tester.tap(find.text('Reorder'));
        await tester.pump();

        final claudeAfter = tester.getTopLeft(
          find.byKey(const ValueKey<String>('Claude Code')),
        );
        final codexAfter = tester.getTopLeft(
          find.byKey(const ValueKey<String>('Codex')),
        );
        expect(claudeAfter.dy, lessThan(codexAfter.dy));
      });

      testWidgets('only rebuilds the provider row that changed', (
        tester,
      ) async {
        final controller = StreamController<DiscoveredSessionsResult>();
        final buildCounts = <String, int>{};
        addTearDown(() async {
          if (!controller.isClosed) {
            await controller.close();
          }
        });

        await tester.pumpWidget(
          _wrap(
            AiSessionProviderList(
              orderedTools: const ['Claude Code', 'Codex'],
              loadSessions: (_) => controller.stream,
              itemBuilder: (context, provider) {
                buildCounts.update(
                  provider.toolName,
                  (count) => count + 1,
                  ifAbsent: () => 1,
                );
                return Text(
                  '${provider.toolName}|${provider.compactStatusLabel}',
                  key: ValueKey<String>(provider.toolName),
                );
              },
            ),
          ),
        );

        expect(buildCounts, {'Claude Code': 1, 'Codex': 1});

        controller.add(
          DiscoveredSessionsResult(
            sessions: const <ToolSessionInfo>[
              ToolSessionInfo(
                toolName: 'Codex',
                sessionId: 'session-1',
                summary: 'Only Codex should rebuild',
              ),
            ],
            attemptedTools: const <String>{'Codex'},
          ),
        );
        await tester.pump();

        expect(buildCounts, {'Claude Code': 1, 'Codex': 2});

        controller.add(
          DiscoveredSessionsResult(
            sessions: const <ToolSessionInfo>[
              ToolSessionInfo(
                toolName: 'Codex',
                sessionId: 'session-1',
                summary: 'Only Codex should rebuild',
              ),
              ToolSessionInfo(
                toolName: 'Codex',
                sessionId: 'session-2',
                summary: 'Extra streamed session should not churn the row',
              ),
            ],
            attemptedTools: const <String>{'Codex'},
          ),
        );
        await tester.pump();

        expect(buildCounts, {'Claude Code': 1, 'Codex': 2});
      });
    });

    group('mergeAiSessionRows', () {
      ToolSessionInfo row(String id, [String? summary]) =>
          ToolSessionInfo(toolName: 'Codex', sessionId: id, summary: summary);
      List<String> ids(List<ToolSessionInfo> rows) => [
        for (final row in rows) row.sessionId,
      ];

      test('keeps shown rows in place and takes their newer data', () {
        final merged = mergeAiSessionRows(
          [row('a', 'old'), row('b')],
          [row('b'), row('a', 'new')],
          prune: false,
        );

        expect(ids(merged.rows), ['a', 'b']);
        expect(merged.rows.first.summary, 'new');
        expect(merged.shifted, isFalse);
      });

      test('appends a new row below every shown row that precedes it', () {
        final merged = mergeAiSessionRows(
          [row('a'), row('b')],
          [row('b'), row('a'), row('c')],
          prune: false,
        );

        expect(ids(merged.rows), ['a', 'b', 'c']);
        expect(merged.shifted, isFalse);
      });

      test('reports a shift when a new row lands above a shown one', () {
        final merged = mergeAiSessionRows(
          [row('a'), row('b')],
          [row('n'), row('a'), row('m'), row('b')],
          prune: false,
        );

        expect(ids(merged.rows), ['n', 'a', 'm', 'b']);
        expect(merged.shifted, isTrue);
      });

      test('keeps rows a partial result omits until asked to prune', () {
        final shown = [row('a'), row('b'), row('c')];

        final kept = mergeAiSessionRows(shown, [row('c')], prune: false);
        expect(ids(kept.rows), ['a', 'b', 'c']);
        expect(kept.shifted, isFalse);

        final pruned = mergeAiSessionRows(shown, [row('c')], prune: true);
        expect(ids(pruned.rows), ['c']);
        expect(pruned.shifted, isTrue);
      });

      test('the first rows never count as a shift', () {
        final merged = mergeAiSessionRows(const [], [
          row('a'),
          row('b'),
        ], prune: false);

        expect(ids(merged.rows), ['a', 'b']);
        expect(merged.shifted, isFalse);
      });
    });

    group('AiSessionPickerSheet', () {
      const filterKey = ValueKey<String>('ai-session-picker-filter');
      const loadingKey = ValueKey<String>('ai-session-picker-loading');
      const placeholdersKey = ValueKey<String>(
        'ai-session-picker-placeholders',
      );

      ToolSessionInfo codex(String id, {String? summary, String? cwd}) =>
          ToolSessionInfo(
            toolName: 'Codex',
            sessionId: id,
            summary: summary,
            workingDirectory: cwd,
          );

      DiscoveredSessionsResult result(List<ToolSessionInfo> sessions) =>
          DiscoveredSessionsResult(
            sessions: sessions,
            attemptedTools: const <String>{'Codex'},
          );

      /// Delivers pending stream events, then draws the frame they asked
      /// for. A pump with no frame scheduled only does the first half.
      Future<void> pumpStream(WidgetTester tester) async {
        await tester.pump();
        await tester.pump();
      }

      /// Closes [controller] after the test unless the test already did.
      /// Awaiting the done future of one closed inside the test would wait
      /// on the test's own zone, which no longer runs by then.
      void closeAtTearDown(
        StreamController<DiscoveredSessionsResult> controller,
      ) => addTearDown(() async {
        if (!controller.isClosed) await controller.close();
      });

      List<ToolSessionInfo> numbered(int count) => [
        for (var index = 0; index < count; index++)
          codex('session-$index', summary: 'Session $index'),
      ];

      /// Pumps a host with an Open button that shows the picker. The returned
      /// reader gives what the picker resolved to, once it has closed.
      Future<ToolSessionInfo? Function()> openPicker(
        WidgetTester tester, {
        required AiSessionLoader loadSessions,
        int initialMaxSessions = 12,
        ValueChanged<ToolSessionInfo>? onSessionLongPress,
        String? longPressHint,
        String? currentSessionId,
        String? title,
      }) async {
        ToolSessionInfo? picked;
        await tester.pumpWidget(
          _wrap(
            Builder(
              builder: (context) => TextButton(
                onPressed: () async {
                  picked = await showAiSessionPickerDialog(
                    context: context,
                    toolName: 'Codex',
                    loadSessions: loadSessions,
                    initialMaxSessions: initialMaxSessions,
                    onSessionLongPress: onSessionLongPress,
                    longPressHint: longPressHint,
                    currentSessionId: currentSessionId,
                    title: title,
                  );
                },
                child: const Text('Open'),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();
        return () => picked;
      }

      testWidgets(
        'agent filter keeps search and combines newest sessions first',
        (tester) async {
          await tester.pumpWidget(
            _wrap(
              AiSessionPickerSheet.forAgents(
                initialMaxSessions: 5,
                agents: {
                  for (final name in ['Codex', 'Pi'])
                    name: AcpResumableSessionPickerConfig.resolve(
                      toolName: name,
                      discoverFallback: (limit) => Stream.value(
                        DiscoveredSessionsResult(
                          sessions: [
                            for (var i = 0; i < 4; i++)
                              ToolSessionInfo(
                                toolName: name,
                                sessionId: '$i',
                                summary: '$name task $i',
                                lastActive: DateTime(
                                  2026,
                                  12,
                                  1,
                                  10 - i,
                                  name == 'Pi' ? 30 : 0,
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                },
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(
            tester.getTopLeft(find.text('Pi task 0')).dy,
            lessThan(tester.getTopLeft(find.text('Codex task 0')).dy),
          );
          expect(find.textContaining('Pi · '), findsWidgets);
          await tester.enterText(find.byKey(filterKey), 'task 1');
          await tester.pumpAndSettle();
          expect(find.text('Show older sessions'), findsNothing);
          expect(find.text('Codex task 1'), findsOneWidget);
          expect(find.text('Pi task 1'), findsOneWidget);
          await tester.tap(find.widgetWithText(ChoiceChip, 'Pi'));
          await tester.pumpAndSettle();
          expect(find.text('Codex task 1'), findsNothing);
          expect(find.text('Pi task 0'), findsNothing);
          expect(find.text('Pi task 1'), findsOneWidget);
          await tester.tap(find.widgetWithText(ChoiceChip, 'All agents'));
          await tester.pumpAndSettle();
          expect(find.text('Codex task 1'), findsOneWidget);
          expect(find.text('Pi task 1'), findsOneWidget);
          expect(find.text('Codex task 0'), findsNothing);
        },
      );

      testWidgets(
        'one failed agent leaves other histories usable and pageable',
        (tester) async {
          await tester.pumpWidget(
            _wrap(
              AiSessionPickerSheet.forAgents(
                initialMaxSessions: 2,
                agents: {
                  'Pi': AcpResumableSessionPickerConfig.resolve(
                    toolName: 'Pi',
                    discoverFallback: (_) =>
                        Stream.error(StateError('unavailable')),
                  ),
                  'Codex': AcpResumableSessionPickerConfig.resolve(
                    toolName: 'Codex',
                    discoverFallback: (limit) =>
                        Stream.value(result(numbered(3).take(limit).toList())),
                  ),
                },
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(find.text('Could not load Pi sessions.'), findsOneWidget);
          expect(find.text('Session 0'), findsOneWidget);
          expect(find.text('Session 2'), findsNothing);
          await tester.tap(find.text('Show older sessions'));
          await tester.pumpAndSettle();
          expect(find.text('Session 2'), findsOneWidget);
          expect(find.text('Show older sessions'), findsNothing);
        },
      );

      testWidgets('loads more sessions while scrolling', (tester) async {
        final requests = <int>[];
        final allSessions = numbered(24);

        await openPicker(
          tester,
          loadSessions: (maxSessions) {
            requests.add(maxSessions);
            return Stream<DiscoveredSessionsResult>.value(
              result(allSessions.take(maxSessions).toList()),
            );
          },
        );

        expect(requests, [12]);

        await tester.drag(
          find.byType(CustomScrollView),
          const Offset(0, -1200),
        );
        await tester.pumpAndSettle();

        expect(requests, [12, 24]);
        expect(find.text('Show older sessions'), findsNothing);
      });

      testWidgets('offers older sessions when the list does not scroll', (
        tester,
      ) async {
        final requests = <int>[];
        final allSessions = numbered(5);

        await openPicker(
          tester,
          initialMaxSessions: 3,
          loadSessions: (maxSessions) {
            requests.add(maxSessions);
            return Stream<DiscoveredSessionsResult>.value(
              result(allSessions.take(maxSessions).toList()),
            );
          },
        );

        expect(find.text('Session 4'), findsNothing);

        await tester.tap(find.text('Show older sessions'));
        await tester.pumpAndSettle();

        expect(requests, [3, 15]);
        expect(find.text('Session 4'), findsOneWidget);
        expect(find.text('Show older sessions'), findsNothing);
      });

      testWidgets('returns the tapped session', (tester) async {
        final selectedSession = codex(
          'session-1',
          summary: 'Fix the tmux menu refresh',
        );

        final picked = await openPicker(
          tester,
          loadSessions: (_) =>
              Stream<DiscoveredSessionsResult>.value(result([selectedSession])),
        );

        expect(find.byType(BottomSheet), findsOneWidget);
        expect(find.text('Resume Codex session'), findsOneWidget);
        expect(find.text('Fix the tmux menu refresh'), findsOneWidget);
        // Too few rows to need a filter.
        expect(find.byKey(filterKey), findsNothing);

        await tester.tap(find.text('Fix the tmux menu refresh'));
        await tester.pumpAndSettle();

        expect(picked(), selectedSession);
        expect(find.byType(BottomSheet), findsNothing);
      });

      testWidgets('reports a held session as a mode override', (tester) async {
        final selectedSession = codex(
          'session-held',
          summary: 'Choose a native window',
        );
        ToolSessionInfo? held;

        final tapped = await openPicker(
          tester,
          loadSessions: (_) =>
              Stream<DiscoveredSessionsResult>.value(result([selectedSession])),
          onSessionLongPress: (session) => held = session,
          longPressHint: 'Hold a session to choose a mode.',
          title: 'Pick up where you left off',
        );

        expect(find.text('Pick up where you left off'), findsOneWidget);
        expect(find.text('Resume Codex session'), findsNothing);
        expect(find.text('Hold a session to choose a mode.'), findsOneWidget);

        await tester.longPress(find.text('Choose a native window'));
        await tester.pumpAndSettle();

        expect(held, selectedSession);
        expect(tapped(), isNull);
        expect(find.byType(BottomSheet), findsNothing);
      });

      testWidgets('says nothing about holding when holding does nothing', (
        tester,
      ) async {
        await openPicker(
          tester,
          loadSessions: (_) => Stream<DiscoveredSessionsResult>.value(
            result([codex('session-1', summary: 'Only tap')]),
          ),
          longPressHint: 'Hold a session to choose a mode.',
        );

        expect(find.text('Hold a session to choose a mode.'), findsNothing);
      });

      testWidgets('streamed updates fill rows in without moving them', (
        tester,
      ) async {
        final controller = StreamController<DiscoveredSessionsResult>();
        closeAtTearDown(controller);

        await openPicker(tester, loadSessions: (_) => controller.stream);

        // Nothing is known yet: outlines of rows, not a blank sheet.
        expect(find.byKey(placeholdersKey), findsOneWidget);
        expect(find.byKey(loadingKey), findsOneWidget);

        controller.add(
          result([
            codex('alpha', summary: 'Alpha'),
            codex('beta', summary: 'Beta'),
          ]),
        );
        await pumpStream(tester);

        expect(find.byKey(placeholdersKey), findsNothing);
        expect(find.byKey(loadingKey), findsOneWidget);
        final betaTop = tester.getTopLeft(find.text('Beta'));

        // The full result reorders, retitles the first row with text that
        // would wrap, and adds a session.
        const longTitle =
            'Alpha grew a much longer title once its transcript was read, '
            'long enough that it would wrap onto a second line of the sheet';
        controller.add(
          result([
            codex('beta', summary: 'Beta'),
            codex('alpha', summary: longTitle),
            codex('gamma', summary: 'Gamma'),
          ]),
        );
        await pumpStream(tester);

        expect(find.text('Alpha'), findsNothing);
        expect(tester.getTopLeft(find.text('Beta')), betaTop);
        expect(
          tester.getTopLeft(find.text(longTitle)).dy,
          lessThan(betaTop.dy),
        );
        expect(
          tester.getTopLeft(find.text('Gamma')).dy,
          greaterThan(betaTop.dy),
        );

        unawaited(controller.close());
        await pumpStream(tester);

        expect(find.byKey(loadingKey), findsNothing);
        expect(tester.getTopLeft(find.text('Beta')), betaTop);
      });

      testWidgets('drops sessions a finished load no longer lists', (
        tester,
      ) async {
        final controller = StreamController<DiscoveredSessionsResult>();
        closeAtTearDown(controller);

        await openPicker(tester, loadSessions: (_) => controller.stream);
        controller.add(
          result([
            codex('stale', summary: 'Stale'),
            codex('kept', summary: 'Kept'),
          ]),
        );
        await pumpStream(tester);
        controller.add(result([codex('kept', summary: 'Kept')]));
        await pumpStream(tester);

        // A partial result can list fewer rows than the one before it.
        expect(find.text('Stale'), findsOneWidget);

        unawaited(controller.close());
        await pumpStream(tester);

        expect(find.text('Stale'), findsNothing);
        expect(find.text('Kept'), findsOneWidget);
      });

      testWidgets('ignores a tap right after a row moved under it', (
        tester,
      ) async {
        final controller = StreamController<DiscoveredSessionsResult>();
        closeAtTearDown(controller);
        final beta = codex('beta', summary: 'Beta');

        final picked = await openPicker(
          tester,
          loadSessions: (_) => controller.stream,
        );
        controller.add(result([codex('alpha', summary: 'Alpha'), beta]));
        await pumpStream(tester);
        controller.add(
          result([
            codex('newest', summary: 'Newest'),
            codex('alpha', summary: 'Alpha'),
            beta,
          ]),
        );
        await pumpStream(tester);

        await tester.tap(find.text('Beta'));
        await tester.pump();

        expect(picked(), isNull);
        expect(find.byType(BottomSheet), findsOneWidget);

        await tester.pump(const Duration(milliseconds: 400));
        await tester.tap(find.text('Beta'));
        await tester.pumpAndSettle();

        expect(picked(), beta);
      });

      testWidgets('ignores a tap right after the filter appears above the '
          'rows', (tester) async {
        final controller = StreamController<DiscoveredSessionsResult>();
        closeAtTearDown(controller);
        final sessions = numbered(8);

        final picked = await openPicker(
          tester,
          loadSessions: (_) => controller.stream,
        );
        controller.add(result(sessions.take(7).toList()));
        await pumpStream(tester);
        expect(find.byType(TextField), findsNothing);

        // The eighth row is appended, so no row changes order, but the
        // filter it brings in pushes every row down.
        controller.add(result(sessions));
        await pumpStream(tester);
        expect(find.byType(TextField), findsOneWidget);

        await tester.tap(find.text('Session 1'));
        await tester.pump();

        expect(picked(), isNull);
        expect(find.byType(BottomSheet), findsOneWidget);

        await tester.pump(const Duration(milliseconds: 400));
        await tester.tap(find.text('Session 1'));
        await tester.pumpAndSettle();

        expect(picked(), sessions[1]);
      });

      testWidgets('ignores a tap right after a late title adds a match above '
          'the filtered rows', (tester) async {
        final controller = StreamController<DiscoveredSessionsResult>();
        closeAtTearDown(controller);
        final keys = codex('keys', summary: 'Rotate the deploy keys');
        List<ToolSessionInfo> rows({required String? firstTitle}) => [
          codex('first', summary: firstTitle),
          ...numbered(7),
          keys,
        ];

        final picked = await openPicker(
          tester,
          loadSessions: (_) => controller.stream,
        );
        controller.add(result(rows(firstTitle: null)));
        await pumpStream(tester);
        await tester.enterText(find.byType(TextField), 'deploy');
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.text('Rotate the deploy keys'), findsOneWidget);

        // No row changes place in the full list, but the first one now
        // matches and slots in above the match already shown.
        controller.add(result(rows(firstTitle: 'Deploy configuration')));
        await pumpStream(tester);
        expect(find.text('Deploy configuration'), findsOneWidget);

        await tester.tap(find.text('Rotate the deploy keys'));
        await tester.pump();

        expect(picked(), isNull);
        expect(find.byType(BottomSheet), findsOneWidget);

        await tester.pump(const Duration(milliseconds: 400));
        await tester.tap(find.text('Rotate the deploy keys'));
        await tester.pumpAndSettle();

        expect(picked()?.sessionId, 'keys');
      });

      testWidgets('filters a long list by title, directory and id', (
        tester,
      ) async {
        final sessions = [
          ...numbered(8),
          codex(
            'deploy-session',
            summary: 'Rotate the deploy keys',
            cwd: '/srv/infra',
          ),
          codex('3f9a1c2e-untitled', cwd: '/srv/website'),
        ];

        await openPicker(
          tester,
          loadSessions: (_) =>
              Stream<DiscoveredSessionsResult>.value(result(sessions)),
        );

        expect(find.byKey(filterKey), findsOneWidget);

        await tester.enterText(find.byKey(filterKey), 'DEPLOY keys');
        await tester.pump();

        expect(find.text('Rotate the deploy keys'), findsOneWidget);
        expect(find.text('Session 0'), findsNothing);

        await tester.enterText(find.byKey(filterKey), 'website');
        await tester.pump();

        expect(find.text('Untitled session'), findsOneWidget);
        expect(find.text('Rotate the deploy keys'), findsNothing);

        await tester.enterText(find.byKey(filterKey), '3f9a');
        await tester.pump();

        expect(find.text('Untitled session'), findsOneWidget);

        await tester.enterText(find.byKey(filterKey), 'kubernetes');
        await tester.pump();

        expect(find.text('no matches'), findsOneWidget);
        expect(find.text('Session 0'), findsNothing);

        await tester.tap(find.text('Clear filter'));
        await tester.pump();

        expect(find.text('no matches'), findsNothing);
        expect(find.text('Session 0'), findsOneWidget);
        expect(find.byKey(filterKey), findsOneWidget);
      });

      testWidgets(
        'keeps autocorrect and keyboard suggestions enabled in the filter '
        'field so swipe typing and dictation stay available',
        (tester) async {
          await openPicker(
            tester,
            loadSessions: (_) =>
                Stream<DiscoveredSessionsResult>.value(result(numbered(8))),
          );

          final editable = tester.widget<EditableText>(
            find.descendant(
              of: find.byKey(filterKey),
              matching: find.byType(EditableText),
            ),
          );
          expect(editable.autocorrect, isTrue);
          expect(editable.enableSuggestions, isTrue);

          await tester.tap(find.byKey(filterKey));
          await tester.pump();

          final clientArgs = tester.testTextInput.setClientArgs;
          expect(clientArgs, isNotNull);
          expect(clientArgs!['autocorrect'], isTrue);
          expect(clientArgs['enableSuggestions'], isTrue);
        },
      );

      testWidgets('an empty result says so and can refresh', (tester) async {
        var loads = 0;

        await openPicker(
          tester,
          loadSessions: (_) {
            loads++;
            return Stream<DiscoveredSessionsResult>.value(
              result(
                loads == 1
                    ? const []
                    : [codex('session-1', summary: 'Started since')],
              ),
            );
          },
        );

        expect(find.text('no sessions yet'), findsOneWidget);
        expect(find.byKey(placeholdersKey), findsNothing);
        expect(find.byKey(loadingKey), findsNothing);

        await tester.tap(find.text('Refresh'));
        await tester.pumpAndSettle();

        expect(loads, 2);
        expect(find.text('no sessions yet'), findsNothing);
        expect(find.text('Started since'), findsOneWidget);
      });

      testWidgets('a failed refresh keeps the rows and offers a retry', (
        tester,
      ) async {
        var loads = 0;
        final first = StreamController<DiscoveredSessionsResult>();
        closeAtTearDown(first);

        await openPicker(
          tester,
          loadSessions: (_) {
            loads++;
            return loads == 1
                ? first.stream
                : Stream<DiscoveredSessionsResult>.value(
                    result([
                      codex('session-1', summary: 'Kept through the failure'),
                      codex('session-2', summary: 'Arrived on retry'),
                    ]),
                  );
          },
        );
        first.add(
          result([codex('session-1', summary: 'Kept through the failure')]),
        );
        await pumpStream(tester);
        first.addError(StateError('connection dropped'));
        await pumpStream(tester);

        expect(find.text('Kept through the failure'), findsOneWidget);
        expect(
          find.text('Couldn’t refresh. This list may be out of date.'),
          findsOneWidget,
        );
        expect(find.byKey(loadingKey), findsNothing);

        await tester.tap(find.text('Retry'));
        await tester.pumpAndSettle();

        expect(loads, 2);
        expect(find.text('Kept through the failure'), findsOneWidget);
        expect(find.text('Arrived on retry'), findsOneWidget);
        expect(
          find.text('Couldn’t refresh. This list may be out of date.'),
          findsNothing,
        );
      });

      testWidgets('a list the host cut short says sessions may be missing', (
        tester,
      ) async {
        var loads = 0;
        await openPicker(
          tester,
          loadSessions: (_) {
            loads++;
            return Stream<DiscoveredSessionsResult>.value(
              DiscoveredSessionsResult(
                sessions: [codex('session-1', summary: 'Read in time')],
                attemptedTools: const <String>{'Codex'},
                incompleteTools: loads == 1
                    ? const <String>{'Codex'}
                    : const <String>{},
              ),
            );
          },
        );
        await tester.pumpAndSettle();

        const notice =
            'The host answered slowly. Some sessions may be missing.';
        expect(find.text('Read in time'), findsOneWidget);
        expect(find.text(notice), findsOneWidget);

        await tester.tap(find.text('Retry'));
        await tester.pumpAndSettle();

        expect(loads, 2);
        expect(find.text('Read in time'), findsOneWidget);
        expect(find.text(notice), findsNothing);
      });

      testWidgets('a list the host cut short keeps rows it did not reach', (
        tester,
      ) async {
        final controller = StreamController<DiscoveredSessionsResult>();
        closeAtTearDown(controller);

        await openPicker(tester, loadSessions: (_) => controller.stream);
        // The cached list, then a refresh that stalled after the first row.
        controller.add(
          result([
            codex('a', summary: 'Alpha'),
            codex('b', summary: 'Beta'),
            codex('c', summary: 'Gamma'),
          ]),
        );
        await pumpStream(tester);
        controller.add(
          DiscoveredSessionsResult(
            sessions: [codex('a', summary: 'Alpha')],
            attemptedTools: const <String>{'Codex'},
            incompleteTools: const <String>{'Codex'},
          ),
        );
        await pumpStream(tester);
        await controller.close();
        await tester.pumpAndSettle();

        expect(find.text('Alpha'), findsOneWidget);
        expect(find.text('Beta'), findsOneWidget);
        expect(find.text('Gamma'), findsOneWidget);
        expect(
          find.text('The host answered slowly. Some sessions may be missing.'),
          findsOneWidget,
        );
        // A slow host is not shown as an error.
        expect(find.byIcon(Icons.error_outline), findsNothing);
      });

      testWidgets('a failed result after rows were shown keeps them', (
        tester,
      ) async {
        final controller = StreamController<DiscoveredSessionsResult>();
        closeAtTearDown(controller);

        await openPicker(tester, loadSessions: (_) => controller.stream);
        controller.add(result([codex('cached', summary: 'From the cache')]));
        await pumpStream(tester);
        controller.add(
          DiscoveredSessionsResult(
            sessions: const <ToolSessionInfo>[],
            failedTools: const <String>{'Codex'},
            attemptedTools: const <String>{'Codex'},
          ),
        );
        unawaited(controller.close());
        await pumpStream(tester);

        expect(find.text('From the cache'), findsOneWidget);
        expect(
          find.text('Couldn’t refresh. This list may be out of date.'),
          findsOneWidget,
        );
      });

      testWidgets('a failure with nothing to show explains and retries', (
        tester,
      ) async {
        var loads = 0;

        await openPicker(
          tester,
          loadSessions: (_) {
            loads++;
            return loads == 1
                ? Stream<DiscoveredSessionsResult>.value(
                    DiscoveredSessionsResult(
                      sessions: const <ToolSessionInfo>[],
                      failedTools: const <String>{'Codex'},
                      attemptedTools: const <String>{'Codex'},
                    ),
                  )
                : Stream<DiscoveredSessionsResult>.error(StateError('down'));
          },
        );

        expect(find.text('Could not load Codex sessions.'), findsOneWidget);
        expect(find.text('no sessions yet'), findsNothing);

        await tester.tap(find.text('Retry'));
        await tester.pumpAndSettle();

        expect(loads, 2);
        expect(
          find.text('Couldn’t load sessions. Check the connection.'),
          findsOneWidget,
        );
      });

      testWidgets('marks the current session and does not pick it', (
        tester,
      ) async {
        final other = codex('session-2', summary: 'Another conversation');

        final picked = await openPicker(
          tester,
          currentSessionId: 'session-1',
          onSessionLongPress: (_) => fail('the current session was held'),
          loadSessions: (_) => Stream<DiscoveredSessionsResult>.value(
            result([
              codex('session-1', summary: 'The open conversation'),
              other,
            ]),
          ),
        );

        expect(find.text('current'), findsOneWidget);

        await tester.tap(find.text('The open conversation'));
        await tester.pumpAndSettle();
        await tester.longPress(find.text('The open conversation'));
        await tester.pumpAndSettle();

        expect(picked(), isNull);
        expect(find.byType(BottomSheet), findsOneWidget);

        await tester.tap(find.text('Another conversation'));
        await tester.pumpAndSettle();

        expect(picked(), other);
      });

      testWidgets('rows read as title, folder and time, at least 44 high', (
        tester,
      ) async {
        final semantics = tester.ensureSemantics();
        await openPicker(
          tester,
          currentSessionId: '3f9a1c2e-77aa',
          loadSessions: (_) => Stream<DiscoveredSessionsResult>.value(
            result([
              ToolSessionInfo(
                toolName: 'Codex',
                sessionId: 'session-1',
                summary: 'Fix   discovery\nfor worktrees',
                workingDirectory: '/Users/demo/Code/MonkeySSH',
                lastActive: DateTime.now().subtract(const Duration(hours: 2)),
              ),
              codex('3f9a1c2e-77aa', cwd: '/Users/demo/Code/infra'),
            ]),
          ),
        );

        expect(find.text('Fix discovery for worktrees'), findsOneWidget);
        expect(find.text('…/MonkeySSH · 2h ago'), findsOneWidget);
        expect(
          find.bySemanticsLabel(
            'Fix discovery for worktrees, in MonkeySSH, 2h ago',
          ),
          findsOneWidget,
        );
        expect(
          find.bySemanticsLabel(
            'Untitled session, 3f9a1c2e, in infra, current session',
          ),
          findsOneWidget,
        );
        expect(find.text('…/infra · 3f9a1c2e'), findsOneWidget);
        for (final element
            in find
                .descendant(
                  of: find.byType(CustomScrollView),
                  matching: find.byType(InkWell),
                )
                .evaluate()) {
          expect(element.size!.height, greaterThanOrEqualTo(44));
        }
        semantics.dispose();
      });

      testWidgets('large text and a narrow screen do not overflow', (
        tester,
      ) async {
        tester.view.physicalSize = const Size(320, 568);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        ToolSessionInfo? picked;
        final sessions = [
          codex(
            'session-long',
            summary:
                'A long first prompt that keeps going well past the width of '
                'a small phone held upright',
            cwd: '/Users/demo/Code/a-directory-with-a-long-name',
          ),
          ...numbered(9),
        ];

        await tester.pumpWidget(
          MaterialApp(
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context)
                  .copyWith(textScaler: const TextScaler.linear(2)),
              child: child!,
            ),
            home: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () async {
                    picked = await showAiSessionPickerDialog(
                      context: context,
                      toolName: 'Codex',
                      currentSessionId: 'session-3',
                      onSessionLongPress: (_) {},
                      longPressHint: 'Hold a session to choose a mode.',
                      loadSessions: (_) =>
                          Stream<DiscoveredSessionsResult>.value(
                            result(sessions),
                          ),
                    );
                  },
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.byKey(filterKey), findsOneWidget);

        // The header takes most of this sheet. It scrolls away with the rows
        // and leaves only the filter in place.
        await tester.drag(find.byType(CustomScrollView), const Offset(0, -600));
        await tester.pumpAndSettle();
        expect(find.text('Resume Codex session').hitTestable(), findsNothing);
        expect(find.byKey(filterKey).hitTestable(), findsOneWidget);

        final firstRow = find.textContaining('A long first prompt');
        await tester.scrollUntilVisible(
          firstRow,
          -80,
          scrollable: find.byType(Scrollable).first,
        );
        await Scrollable.ensureVisible(tester.element(firstRow), alignment: 1);
        await tester.pumpAndSettle();
        await tester.tap(firstRow);
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(picked?.sessionId, 'session-long');
      });
    });
  });
}
