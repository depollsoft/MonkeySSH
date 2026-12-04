// ignore_for_file: public_member_api_docs

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/presentation/models/acp_ongoing_activity.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart';
import 'package:monkeyssh/presentation/widgets/acp_markdown_paths.dart';
import 'package:monkeyssh/presentation/widgets/acp_ongoing_activity_bar.dart';
import 'package:monkeyssh/presentation/widgets/acp_tool_call.dart';

import '../helpers/acp_background_probe.dart';

Widget _wrap(Widget child, ThemeData theme) => MaterialApp(
  theme: theme,
  home: MediaQuery(
    data: const MediaQueryData(disableAnimations: true),
    child: Scaffold(
      body: Align(
        alignment: Alignment.bottomCenter,
        child: SizedBox(width: 390, child: SingleChildScrollView(child: child)),
      ),
    ),
  ),
);

AcpToolCall _backgroundCall({required bool running}) => AcpToolCall(
  id: 'toolu_bg',
  title: 'sleep 20; echo done',
  kind: AcpToolKind.execute,
  status: running ? AcpToolStatus.running : AcpToolStatus.completed,
  isStreaming: running,
  presentation: AcpCommandToolPresentation(
    command: 'sleep 20; echo done',
    description: 'Sleep 20s then print a marker',
    streamedOutput: 'Command running in background with ID: bk1.',
    isLiveOutput: running,
    runsInBackground: true,
    outputPath: probeOutputPath,
  ),
);

void registerWidgetAcpBackgroundWorkTests() {
  group('background work widgets', () {
    setUp(() => FluttyTheme.debugUseSystemFonts = true);
    tearDown(() => FluttyTheme.debugUseSystemFonts = false);

    for (final (name, theme) in [
      ('dark', FluttyTheme.dark),
      ('light', FluttyTheme.light),
    ]) {
      testWidgets('activity bar lists background commands and watches '
          '($name)', (tester) async {
        final selected = <AcpActivityTarget>[];
        const target = AcpActivityEntryTarget(0, 'tool-toolu_bg');
        await tester.pumpWidget(
          _wrap(
            AcpOngoingActivityBar(
              maxDetailHeight: 400,
              agents: const [],
              onOpenAgent: (_) {},
              onSelect: selected.add,
              items: [
                const AcpOngoingItem(
                  AcpActivityKind.background,
                  AcpActivityPhase.running,
                  'Sleep 20s then print a marker',
                  'Background command · sleep 20; echo done',
                  target,
                ),
                AcpOngoingItem(
                  AcpActivityKind.watch,
                  AcpActivityPhase.waiting,
                  'Watching: probe ticks',
                  'Monitor',
                  const AcpActivityDetailsTarget('Watching', 'Monitor'),
                  until: DateTime(2026, 11, 29, 16, 5),
                ),
                AcpOngoingItem(
                  AcpActivityKind.schedule,
                  AcpActivityPhase.waiting,
                  'Scheduled: Check deploy',
                  'Scheduled',
                  const AcpActivityDetailsTarget('Scheduled', 'Scheduled'),
                  until: DateTime(2026, 11, 29, 16, 10),
                ),
                const AcpOngoingItem(
                  AcpActivityKind.background,
                  AcpActivityPhase.running,
                  'npm run watch',
                  'Background command · Running',
                  target,
                  titleIsCommand: true,
                ),
              ],
            ),
            theme,
          ),
        );
        await tester.tap(find.text('2 running · 1 watching · 1 scheduled'));
        await tester.pump();

        final description = tester.widget<Text>(
          find.text('Sleep 20s then print a marker'),
        );
        expect(
          description.style?.fontFamily,
          isNot(FluttyTheme.monoStyle.fontFamily),
        );
        expect(
          find.text('Background command · sleep 20; echo done'),
          findsOneWidget,
        );
        expect(find.text('Watching: probe ticks'), findsOneWidget);
        expect(find.text('Monitor · Ends by 4:05 PM'), findsOneWidget);
        expect(find.text('Scheduled: Check deploy'), findsOneWidget);
        expect(find.text('Scheduled · Fires at 4:10 PM'), findsOneWidget);
        expect(find.byIcon(Icons.visibility_outlined), findsOneWidget);
        expect(find.byIcon(Icons.schedule_outlined), findsOneWidget);
        expect(find.byIcon(Icons.terminal), findsNWidgets(2));
        expect(
          tester.widget<Text>(find.text('npm run watch')).style?.fontFamily,
          FluttyTheme.monoStyle.fontFamily,
        );

        await tester.tap(find.text('Sleep 20s then print a marker'));
        await tester.pump();
        expect(selected.single, same(target));
        expect(tester.takeException(), isNull);
      });

      testWidgets('a background command card says it runs on and opens its '
          'output ($name)', (tester) async {
        final taps = <(String, String?)>[];
        Widget card({required bool running}) => _wrap(
          AcpToolCallView(
            toolCall: _backgroundCall(running: running),
            initiallyExpanded: true,
            onTapLink: (text, href, title) => taps.add((text, href)),
          ),
          theme,
        );

        await tester.pumpWidget(card(running: true));
        await tester.pump();
        expect(find.text('in background'), findsOneWidget);
        expect(find.text('Running in background'), findsOneWidget);
        expect(find.text(probeOutputPath), findsOneWidget);

        await tester.tap(find.text('Open output'));
        expect(taps, [(probeOutputPath, acpMarkdownPathHref(probeOutputPath))]);

        await tester.pumpWidget(card(running: false));
        await tester.pump();
        expect(find.text('in background'), findsNothing);
        expect(find.text('Ran in background'), findsOneWidget);
        expect(find.text('Open output'), findsOneWidget);
        expect(tester.takeException(), isNull);
      });

      testWidgets('monitor and schedule cards render live waiting labels '
          '($name)', (tester) async {
        await tester.pumpWidget(
          _wrap(
            Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                AcpToolCallView(
                  toolCall: AcpToolCall(
                    id: 'toolu_mon',
                    title: 'Monitor',
                    status: AcpToolStatus.running,
                    backgroundStatusLabel: 'watching',
                  ),
                ),
                AcpToolCallView(
                  toolCall: AcpToolCall(
                    id: 'toolu_wake',
                    title: 'ScheduleWakeup',
                    backgroundStatusLabel: 'scheduled',
                  ),
                ),
              ],
            ),
            theme,
          ),
        );
        await tester.pump();
        expect(find.text('watching'), findsOneWidget);
        expect(find.text('scheduled'), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }
  });
}
