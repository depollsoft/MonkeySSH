// ignore_for_file: public_member_api_docs

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart';
import 'package:monkeyssh/presentation/widgets/acp_diff.dart';
import 'package:monkeyssh/presentation/widgets/acp_live_tool_ticker.dart';
import 'package:monkeyssh/presentation/widgets/acp_tool_call.dart';
import 'package:monkeyssh/presentation/widgets/acp_tool_call_group.dart';
import 'package:monkeyssh/presentation/widgets/cursor_block.dart';

Widget _wrap(
  Widget child, {
  ThemeData? theme,
  bool disableAnimations = true,
  double textScale = 1,
  double? width,
}) => MaterialApp(
  theme: theme ?? FluttyTheme.dark,
  home: MediaQuery(
    data: MediaQueryData(
      disableAnimations: disableAnimations,
      textScaler: TextScaler.linear(textScale),
    ),
    child: Scaffold(
      body: SingleChildScrollView(
        child: width == null ? child : SizedBox(width: width, child: child),
      ),
    ),
  ),
);

AcpToolCallEntry _entry(
  String id, {
  required String title,
  AcpToolKind kind = AcpToolKind.read,
  AcpToolStatus status = AcpToolStatus.completed,
  String? rawInput,
  String? rawOutput,
  List<AcpToolLocation> locations = const [],
  List<AcpDiff> diffs = const [],
  DateTime? startedAt,
}) => AcpToolCallEntry(
  id: id,
  toolCall: AcpToolCall(
    id: id,
    title: title,
    kind: kind,
    status: status,
    rawInput: rawInput,
    rawOutput: rawOutput,
    locations: locations,
    diffs: diffs,
    startedAt: startedAt,
  ),
);

void main() {
  group('AcpToolCallGroupView', () {
    setUp(() => FluttyTheme.debugUseSystemFonts = true);
    tearDown(() => FluttyTheme.debugUseSystemFonts = false);

    testWidgets('summarizes homogeneous and mixed runs with diff tallies', (
      tester,
    ) async {
      final reads = [
        _entry(
          'r1',
          title: 'Read',
          rawInput: 'path: lib/a.dart',
          rawOutput: 'a',
        ),
        _entry(
          'r2',
          title: 'Read',
          rawInput: 'path: lib/b.dart',
          rawOutput: 'b',
        ),
        _entry(
          'r3',
          title: 'Read',
          rawInput: 'path: lib/c.dart',
          rawOutput: 'c',
        ),
        _entry(
          'r4',
          title: 'Read',
          rawInput: 'path: lib/d.dart',
          rawOutput: 'd',
        ),
      ];
      await tester.pumpWidget(_wrap(AcpToolCallGroupView(entries: reads)));
      await tester.pump();
      expect(
        find.textContaining('4 reads', findRichText: true),
        findsOneWidget,
      );
      expect(
        find.textContaining('a.dart, b.dart, +2', findRichText: true),
        findsOneWidget,
      );
      expect(find.byIcon(Icons.check_rounded), findsOneWidget);
      expect(find.byType(AcpToolCallView), findsNothing);

      final mixed = [
        _entry('m1', title: 'Read', rawInput: 'path: pubspec.yaml'),
        _entry(
          'm2',
          title: 'Search',
          kind: AcpToolKind.search,
          rawInput: 'query: theme',
        ),
        _entry(
          'm3',
          title: 'Edit a',
          kind: AcpToolKind.edit,
          diffs: const [
            AcpDiff(
              path: 'lib/a.dart',
              unifiedDiff: '@@ -1 +1,2 @@\n-old\n+new1\n+new2',
            ),
          ],
        ),
        _entry(
          'm4',
          title: 'Edit b',
          kind: AcpToolKind.edit,
          diffs: const [
            AcpDiff(path: 'lib/b.dart', unifiedDiff: '@@ -1 +1 @@\n-x\n+y'),
          ],
        ),
        _entry('m5', title: 'Run tests', kind: AcpToolKind.execute),
      ];
      await tester.pumpWidget(_wrap(AcpToolCallGroupView(entries: mixed)));
      await tester.pump();
      expect(
        find.textContaining('5 tools', findRichText: true),
        findsOneWidget,
      );
      expect(
        find.textContaining('2 edit, 1 read, 1 search, …', findRichText: true),
        findsOneWidget,
      );
      expect(find.text('+3'), findsOneWidget);
      expect(find.text('-2'), findsOneWidget);
    });

    testWidgets(
      'shows live ticker when collapsed and keeps a single CursorBlock',
      (tester) async {
        final entries = [
          _entry('t1', title: 'Read', rawInput: 'path: lib/a.dart'),
          _entry(
            't2',
            title: 'Run tests',
            kind: AcpToolKind.execute,
            status: AcpToolStatus.running,
            rawInput: 'command: flutter test',
            rawOutput: 'running...',
          ),
          _entry(
            't3',
            title: 'Analyze',
            kind: AcpToolKind.execute,
            status: AcpToolStatus.pending,
            rawInput: 'command: flutter analyze',
          ),
        ];

        await tester.pumpWidget(_wrap(AcpToolCallGroupView(entries: entries)));
        await tester.pump();

        expect(find.byType(CursorBlock), findsOneWidget);
        expect(find.text('1/3'), findsOneWidget);
        expect(find.text('Run tests'), findsOneWidget);
        expect(find.textContaining('flutter test'), findsOneWidget);
        expect(find.text('+1'), findsOneWidget);

        // Expanding hides the collapsed ticker and keeps the single CursorBlock
        // in the group header (none inside child AcpToolCallView rows).
        await tester.tap(find.byKey(const ValueKey('acp-tool-group-header')));
        await tester.pump();

        expect(find.byType(AcpToolCallView), findsNWidgets(3));
        expect(find.byType(CursorBlock), findsOneWidget);
        expect(find.byIcon(Icons.sync), findsOneWidget);
        expect(find.text('+1'), findsNothing);
        // Child calls pass autoExpandWhenActive: false so running output stays
        // collapsed until the user taps the child row.
        expect(find.textContaining('running...'), findsNothing);
      },
    );

    testWidgets('leads the live ticker with the running call’s reason', (
      tester,
    ) async {
      final entries = [
        _entry('t1', title: 'Read', rawInput: 'path: lib/a.dart'),
        AcpToolCallEntry(
          id: 't2',
          toolCall: AcpToolCall(
            id: 't2',
            title: 'flutter test',
            kind: AcpToolKind.execute,
            status: AcpToolStatus.running,
            subject: 'flutter test',
            reason: 'Run the widget tests',
          ),
        ),
      ];

      await tester.pumpWidget(_wrap(AcpToolCallGroupView(entries: entries)));
      await tester.pump();

      expect(find.text('Run the widget tests · flutter test'), findsOneWidget);
    });

    testWidgets('displays failed badge, icon, and error border', (
      tester,
    ) async {
      final settledFailure = [
        _entry('f1', title: 'Read'),
        _entry('f2', title: 'Run tests', status: AcpToolStatus.failed),
      ];
      await tester.pumpWidget(
        _wrap(AcpToolCallGroupView(entries: settledFailure)),
      );
      await tester.pump();

      expect(find.text('1 failed'), findsOneWidget);
      expect(find.byIcon(Icons.error_outline), findsOneWidget);
      final settledBox = tester.widget<DecoratedBox>(
        find
            .descendant(
              of: find.byType(AcpToolCallGroupView),
              matching: find.byType(DecoratedBox),
            )
            .first,
      );
      final settledBorder =
          (settledBox.decoration as BoxDecoration).border! as Border;
      expect(
        settledBorder.top.color,
        FluttyTheme.dark.colorScheme.error.withValues(alpha: 0.65),
      );

      // While still active with failures, the group header retains CursorBlock
      // as its leading indicator and pairs the failed badge with an error icon.
      final activeFailure = [
        _entry('a1', title: 'Read', status: AcpToolStatus.failed),
        _entry('a2', title: 'Run tests', status: AcpToolStatus.running),
      ];
      await tester.pumpWidget(
        _wrap(AcpToolCallGroupView(entries: activeFailure)),
      );
      await tester.pump();

      expect(find.byType(CursorBlock), findsOneWidget);
      expect(find.byIcon(Icons.error_outline), findsOneWidget);
      expect(find.text('1 failed'), findsOneWidget);
      expect(find.text('1/2'), findsOneWidget);
    });

    testWidgets('expands group and individual child call details on tap', (
      tester,
    ) async {
      final entries = [
        _entry(
          'c1',
          title: 'Read config',
          rawInput: 'path: pubspec.yaml',
          rawOutput: 'name: monkeyssh',
        ),
        _entry(
          'c2',
          title: 'Apply edit',
          kind: AcpToolKind.edit,
          diffs: const [
            AcpDiff(
              path: 'lib/app.dart',
              unifiedDiff: '@@ -1 +1 @@\n-old\n+new',
            ),
          ],
        ),
      ];

      await tester.pumpWidget(_wrap(AcpToolCallGroupView(entries: entries)));
      await tester.pump();
      expect(find.byType(AcpToolCallView), findsNothing);

      await tester.tap(find.byKey(const ValueKey('acp-tool-group-header')));
      await tester.pump();
      expect(find.byType(AcpToolCallView), findsNWidgets(2));
      expect(find.textContaining('name: monkeyssh'), findsNothing);
      expect(find.byType(AcpDiffView), findsNothing);

      await tester.tap(find.byKey(const ValueKey('group-tool-c1')));
      await tester.pump();
      expect(
        find.textContaining(
          'input:\n  path: pubspec.yaml\nresult:\n  name: monkeyssh',
        ),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const ValueKey('group-tool-c2')));
      await tester.pump();
      expect(find.byType(AcpDiffView), findsOneWidget);
      expect(find.text('-old'), findsOneWidget);
      expect(find.text('+new'), findsOneWidget);
    });

    testWidgets('honours disableAnimations for reduced motion', (tester) async {
      final entries = [
        _entry('m1', title: 'Read a', rawOutput: 'alpha'),
        _entry('m2', title: 'Read b', rawOutput: 'beta'),
      ];

      await tester.pumpWidget(_wrap(AcpToolCallGroupView(entries: entries)));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('acp-tool-group-header')));
      await tester.pump();
      expect(find.byType(SizeTransition), findsNothing);
      expect(find.byType(AcpToolCallView), findsNWidgets(2));

      // Collapse under reduced motion unmounts immediately.
      await tester.tap(find.byKey(const ValueKey('acp-tool-group-header')));
      await tester.pump();
      expect(find.byType(AcpToolCallView), findsNothing);

      // With animations enabled, expanding uses SizeTransition and collapsing
      // keeps rows mounted while sliding shut so no blank box flashes.
      await tester.pumpWidget(
        _wrap(AcpToolCallGroupView(entries: entries), disableAnimations: false),
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('acp-tool-group-header')));
      await tester.pump();
      expect(find.byType(SizeTransition), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 160));
      expect(find.byType(AcpToolCallView), findsNWidgets(2));

      // Expanding a child row and then collapsing the group keeps the child's
      // expanded output mounted mid-collapse instead of resetting child state.
      await tester.tap(find.byKey(const ValueKey('group-tool-m1')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 160));
      expect(find.textContaining('alpha'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('acp-tool-group-header')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 75));
      expect(find.byType(AcpToolCallView), findsNWidgets(2));
      expect(find.textContaining('alpha'), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 120));
      expect(find.byType(AcpToolCallView), findsNothing);
    });

    testWidgets(
      'suppresses live ticker flicker for quick tool bursts and holds across '
      'short gaps',
      (tester) async {
        final baseEntries = [
          _entry('e1', title: 'Edit a', kind: AcpToolKind.edit),
          _entry('e2', title: 'Edit b', kind: AcpToolKind.edit),
        ];
        await tester.pumpWidget(
          _wrap(AcpToolCallGroupView(entries: baseEntries)),
        );
        await tester.pump();
        final collapsedHeight = tester
            .getSize(find.byType(AcpToolCallGroupView))
            .height;
        expect(find.byType(AcpLiveToolTicker), findsNothing);

        // A quick third edit starts and finishes within 100ms: the ticker
        // never appears and the group height never jumps.
        final quickPending = [
          ...baseEntries,
          _entry(
            'e3',
            title: 'Edit c',
            kind: AcpToolKind.edit,
            status: AcpToolStatus.pending,
            rawInput: 'path: turns.mjs',
          ),
        ];
        await tester.pumpWidget(
          _wrap(AcpToolCallGroupView(entries: quickPending)),
        );
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.byType(AcpLiveToolTicker), findsNothing);
        expect(
          tester.getSize(find.byType(AcpToolCallGroupView)).height,
          closeTo(collapsedHeight, 0.1),
        );

        final quickDone = [
          ...baseEntries,
          _entry('e3', title: 'Edit c', kind: AcpToolKind.edit),
        ];
        await tester.pumpWidget(
          _wrap(AcpToolCallGroupView(entries: quickDone)),
        );
        await tester.pump(kAcpLiveToolTickerAppearDelay);
        expect(find.byType(AcpLiveToolTicker), findsNothing);

        // A sustained tool past the appear delay shows the ticker, stays
        // steady across a 100ms idle gap before the next tool, and hides
        // after remaining idle past the hide grace.
        final slowRunning = [
          ...quickDone,
          _entry(
            'e4',
            title: 'Run tests',
            kind: AcpToolKind.execute,
            status: AcpToolStatus.running,
            rawInput: 'command: node --test',
          ),
        ];
        await tester.pumpWidget(
          _wrap(AcpToolCallGroupView(entries: slowRunning)),
        );
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.byType(AcpLiveToolTicker), findsNothing);
        await tester.pump(kAcpLiveToolTickerAppearDelay);
        expect(find.byType(AcpLiveToolTicker), findsOneWidget);
        expect(find.text('Run tests'), findsOneWidget);

        final briefIdle = [
          ...quickDone,
          _entry('e4', title: 'Run tests', kind: AcpToolKind.execute),
        ];
        await tester.pumpWidget(
          _wrap(AcpToolCallGroupView(entries: briefIdle)),
        );
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.byType(AcpLiveToolTicker), findsOneWidget);

        final nextTool = [
          ...briefIdle,
          _entry(
            'e5',
            title: 'Run lint',
            kind: AcpToolKind.execute,
            status: AcpToolStatus.running,
            rawInput: 'command: dart analyze',
          ),
        ];
        await tester.pumpWidget(_wrap(AcpToolCallGroupView(entries: nextTool)));
        await tester.pump();
        expect(find.byType(AcpLiveToolTicker), findsOneWidget);
        expect(find.text('Run lint'), findsOneWidget);

        final allDone = [
          ...briefIdle,
          _entry('e5', title: 'Run lint', kind: AcpToolKind.execute),
        ];
        await tester.pumpWidget(_wrap(AcpToolCallGroupView(entries: allDone)));
        await tester.pump(kAcpLiveToolTickerHideDelay);
        expect(find.byType(AcpLiveToolTicker), findsNothing);
      },
    );

    testWidgets(
      'freshly mounted ticker with newly started active call dwells before '
      'showing and expands immediately when already past dwell',
      (tester) async {
        var clock = DateTime(2026, 12, 4, 19);
        final freshCall = AcpToolCall(
          id: 'f2',
          title: 'Edit b',
          kind: AcpToolKind.edit,
          startedAt: clock,
        );
        await tester.pumpWidget(
          _wrap(
            AcpDebouncedLiveToolTicker(
              active: freshCall,
              additionalActiveCount: 0,
              isRunning: false,
              now: () => clock,
            ),
          ),
        );
        clock = clock.add(const Duration(milliseconds: 100));
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.byType(AcpLiveToolTicker), findsNothing);

        clock = clock.add(kAcpLiveToolTickerAppearDelay);
        await tester.pump(kAcpLiveToolTickerAppearDelay);
        expect(find.byType(AcpLiveToolTicker), findsOneWidget);

        // Mounting an already-running call older than the dwell shows right
        // away without waiting another 400ms.
        final oldCall = AcpToolCall(
          id: 'f3',
          title: 'Run tests',
          kind: AcpToolKind.execute,
          status: AcpToolStatus.running,
          startedAt: clock.subtract(const Duration(seconds: 2)),
        );
        await tester.pumpWidget(
          _wrap(
            AcpDebouncedLiveToolTicker(
              key: const ValueKey('already-running-ticker'),
              active: oldCall,
              additionalActiveCount: 0,
              isRunning: true,
              now: () => clock,
            ),
          ),
        );
        await tester.pump();
        expect(find.byType(AcpLiveToolTicker), findsOneWidget);
      },
    );

    testWidgets(
      'recomputes ticker dwell when active tool changes before dwell expires',
      (tester) async {
        final base = [
          _entry('r1', title: 'Edit a', kind: AcpToolKind.edit),
          _entry('r2', title: 'Edit b', kind: AcpToolKind.edit),
        ];
        await tester.pumpWidget(_wrap(AcpToolCallGroupView(entries: base)));
        await tester.pump();

        // Tool r3 starts and runs for 300ms (still below the 400ms dwell).
        await tester.pumpWidget(
          _wrap(
            AcpToolCallGroupView(
              entries: [
                ...base,
                _entry(
                  'r3',
                  title: 'Edit c',
                  kind: AcpToolKind.edit,
                  status: AcpToolStatus.running,
                ),
              ],
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byType(AcpLiveToolTicker), findsNothing);

        // Tool r3 finishes and r4 starts in the same rebuild: the dwell
        // resets for r4, so after 110ms (410ms total) r4 still has not flashed
        // the ticker.
        await tester.pumpWidget(
          _wrap(
            AcpToolCallGroupView(
              entries: [
                ...base,
                _entry('r3', title: 'Edit c', kind: AcpToolKind.edit),
                _entry(
                  'r4',
                  title: 'Edit d',
                  kind: AcpToolKind.edit,
                  status: AcpToolStatus.running,
                ),
              ],
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 110));
        expect(find.byType(AcpLiveToolTicker), findsNothing);

        // Completing r4 after 110ms never surfaces the ticker.
        await tester.pumpWidget(
          _wrap(
            AcpToolCallGroupView(
              entries: [
                ...base,
                _entry('r3', title: 'Edit c', kind: AcpToolKind.edit),
                _entry('r4', title: 'Edit d', kind: AcpToolKind.edit),
              ],
            ),
          ),
        );
        await tester.pump(kAcpLiveToolTickerAppearDelay);
        expect(find.byType(AcpLiveToolTicker), findsNothing);
      },
    );

    testWidgets(
      'preserves expanded child rows when TickerMode toggles and keeps the '
      'previous ticker snapshot while collapsing',
      (tester) async {
        final entries = [
          _entry('t1', title: 'Read a', rawOutput: 'alpha'),
          _entry('t2', title: 'Read b', rawOutput: 'beta'),
        ];

        Widget buildWithTickerMode({required bool tickersEnabled}) =>
            TickerMode(
              enabled: tickersEnabled,
              child: _wrap(
                AcpToolCallGroupView(entries: entries),
                disableAnimations: false,
              ),
            );

        await tester.pumpWidget(buildWithTickerMode(tickersEnabled: true));
        await tester.pump();
        await tester.tap(find.byKey(const ValueKey('acp-tool-group-header')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 160));
        await tester.tap(find.byKey(const ValueKey('group-tool-t1')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 160));
        expect(find.textContaining('alpha'), findsOneWidget);

        // Covering the route disables TickerMode; returning must preserve the
        // expanded child row's state.
        await tester.pumpWidget(buildWithTickerMode(tickersEnabled: false));
        await tester.pump();
        await tester.pumpWidget(buildWithTickerMode(tickersEnabled: true));
        await tester.pump();
        expect(find.textContaining('alpha'), findsOneWidget);

        // If a fresh tool arrives while a previous ticker is mid-collapse, the
        // collapsing animation keeps the previous tool instead of leaking the
        // new dwelling tool before its dwell elapses.
        final firstCall = AcpToolCall(
          id: 'old-call',
          title: 'First tool',
          status: AcpToolStatus.running,
        );
        final secondCall = AcpToolCall(
          id: 'new-call',
          title: 'Second tool',
          status: AcpToolStatus.running,
        );
        await tester.pumpWidget(
          _wrap(
            AcpDebouncedLiveToolTicker(
              active: firstCall,
              additionalActiveCount: 0,
              isRunning: true,
            ),
            disableAnimations: false,
          ),
        );
        await tester.pump();
        expect(find.text('First tool'), findsOneWidget);

        // Idle past the 250ms hide grace so the 150ms collapse starts.
        await tester.pumpWidget(
          _wrap(
            const AcpDebouncedLiveToolTicker(
              active: null,
              additionalActiveCount: 0,
              isRunning: false,
            ),
            disableAnimations: false,
          ),
        );
        await tester.pump(kAcpLiveToolTickerHideDelay);
        await tester.pump(const Duration(milliseconds: 50));

        // Second tool arrives mid-collapse: still shows First tool until
        // collapse finishes, never leaking Second tool early.
        await tester.pumpWidget(
          _wrap(
            AcpDebouncedLiveToolTicker(
              active: secondCall,
              additionalActiveCount: 0,
              isRunning: true,
            ),
            disableAnimations: false,
          ),
        );
        await tester.pump();
        expect(find.text('Second tool'), findsNothing);
      },
    );

    testWidgets(
      'renders cleanly across light/dark and narrow scaled viewports',
      (tester) async {
        final entries = [
          _entry(
            'n1',
            title: 'Edit deeply nested configuration file',
            kind: AcpToolKind.edit,
            status: AcpToolStatus.failed,
            rawInput: 'path: lib/very/long/path/to/configuration_file.dart',
            diffs: const [
              AcpDiff(
                path: 'lib/very/long/path/to/configuration_file.dart',
                unifiedDiff: '@@ -1 +1,2 @@\n-old\n+new1\n+new2',
              ),
            ],
          ),
          _entry(
            'n2',
            title: 'Run integration verification suite',
            kind: AcpToolKind.execute,
            status: AcpToolStatus.running,
            rawInput: 'command: flutter test --reporter expanded',
          ),
        ];

        for (final theme in [FluttyTheme.light, FluttyTheme.dark]) {
          await tester.pumpWidget(
            _wrap(
              AcpToolCallGroupView(entries: entries),
              theme: theme,
              textScale: 2,
              width: 280,
            ),
          );
          await tester.pump();
          expect(tester.takeException(), isNull);

          await tester.tap(find.byKey(const ValueKey('acp-tool-group-header')));
          await tester.pump();
          expect(tester.takeException(), isNull);
        }
      },
    );

    testWidgets('revealEntryId and revealToken expand group and target child', (
      tester,
    ) async {
      final entries = [
        _entry('s1', title: 'Read one', rawOutput: 'first output'),
        _entry('s2', title: 'Read two', rawOutput: 'needle in second output'),
      ];

      await tester.pumpWidget(_wrap(AcpToolCallGroupView(entries: entries)));
      await tester.pump();
      expect(find.byType(AcpToolCallView), findsNothing);

      await tester.pumpWidget(
        _wrap(
          AcpToolCallGroupView(
            entries: entries,
            revealEntryId: 's2',
            revealToken: 1,
          ),
        ),
      );
      await tester.pump();

      expect(find.byType(AcpToolCallView), findsNWidgets(2));
      expect(find.textContaining('first output'), findsNothing);
      expect(find.textContaining('needle in second output'), findsOneWidget);
    });

    testWidgets(
      'shows partial cancelled count and keeps expanded child semantics independent',
      (tester) async {
        final semantics = tester.ensureSemantics();
        final entries = [
          _entry('c1', title: 'Read first'),
          _entry('c2', title: 'Read second', status: AcpToolStatus.cancelled),
        ];

        await tester.pumpWidget(_wrap(AcpToolCallGroupView(entries: entries)));
        await tester.pump();
        expect(find.text('1 cancelled'), findsOneWidget);

        await tester.tap(find.byKey(const ValueKey('acp-tool-group-header')));
        await tester.pump();
        expect(
          tester
              .getSemantics(find.byKey(const ValueKey('group-tool-c1')))
              .label,
          'Read first, Completed',
        );
        expect(
          tester
              .getSemantics(find.byKey(const ValueKey('group-tool-c2')))
              .label,
          'Read second, Cancelled',
        );
        semantics.dispose();
      },
    );

    testWidgets(
      'supports VoiceOver/TalkBack tap semantics on group and child rows',
      (tester) async {
        final semantics = tester.ensureSemantics();
        final entries = [
          _entry(
            'g1',
            title: 'Read first',
            rawInput: 'path: lib/a.dart',
            rawOutput: 'alpha output',
          ),
          _entry('g2', title: 'Read second', rawInput: 'path: lib/b.dart'),
        ];

        await tester.pumpWidget(_wrap(AcpToolCallGroupView(entries: entries)));
        await tester.pump();

        final groupNode = find.semantics.byLabel(RegExp('^2 reads'));
        expect(
          tester.getSemantics(find.bySemanticsLabel(RegExp('^2 reads'))),
          isSemantics(isButton: true, isExpanded: false, hasTapAction: true),
        );
        expect(find.byType(AcpToolCallView), findsNothing);

        tester.semantics.tap(groupNode);
        await tester.pump();
        expect(find.byType(AcpToolCallView), findsNWidgets(2));
        expect(
          tester.getSemantics(find.bySemanticsLabel(RegExp('^2 reads'))),
          isSemantics(isButton: true, isExpanded: true, hasTapAction: true),
        );

        final childNode = find.semantics.byLabel(
          'Read first, lib/a.dart, Completed',
        );
        expect(
          tester.getSemantics(find.byKey(const ValueKey('group-tool-g1'))),
          isSemantics(isButton: true, isExpanded: false, hasTapAction: true),
        );
        tester.semantics.tap(childNode);
        await tester.pump();
        expect(find.textContaining('alpha output'), findsOneWidget);
        expect(
          tester.getSemantics(find.byKey(const ValueKey('group-tool-g1'))),
          isSemantics(isButton: true, isExpanded: true, hasTapAction: true),
        );

        tester.semantics.tap(groupNode);
        await tester.pump();
        expect(find.byType(AcpToolCallView), findsNothing);
        semantics.dispose();
      },
    );

    testWidgets(
      'batches long expanded runs and expands batch for revealEntryId',
      (tester) async {
        final entries = [
          for (var i = 0; i < 45; i++)
            _entry(
              'b$i',
              title: 'Read $i',
              rawInput: 'path: lib/file_$i.dart',
              rawOutput: i == 42 ? 'needle in 42' : 'output $i',
            ),
        ];

        await tester.pumpWidget(_wrap(AcpToolCallGroupView(entries: entries)));
        await tester.pump();

        await tester.tap(find.byKey(const ValueKey('acp-tool-group-header')));
        await tester.pump();
        expect(find.byType(AcpToolCallView), findsNWidgets(20));
        final showMore = find.byKey(const ValueKey('acp-tool-group-show-more'));
        expect(showMore, findsOneWidget);
        expect(find.text('Show 20 more (25 remaining)'), findsOneWidget);

        await tester.ensureVisible(showMore);
        await tester.pump();
        await tester.tap(showMore);
        await tester.pump();
        expect(find.byType(AcpToolCallView), findsNWidgets(40));
        expect(find.text('Show 5 more (5 remaining)'), findsOneWidget);

        await tester.ensureVisible(showMore);
        await tester.pump();
        await tester.tap(showMore);
        await tester.pump();
        expect(find.byType(AcpToolCallView), findsNWidgets(45));
        expect(showMore, findsNothing);

        // Fresh mount with revealToken/revealEntryId beyond the first batch
        // expands to include the revealed tool.
        await tester.pumpWidget(
          _wrap(
            AcpToolCallGroupView(
              key: const ValueKey('fresh-batched-group'),
              entries: entries,
              revealEntryId: 'b42',
              revealToken: 1,
            ),
          ),
        );
        await tester.pump();
        expect(find.byType(AcpToolCallView), findsNWidgets(45));
        expect(find.byKey(const ValueKey('group-tool-b42')), findsOneWidget);
        expect(find.textContaining('needle in 42'), findsOneWidget);
      },
    );

    testWidgets(
      'shows paused indicator and paused label for paused-only groups',
      (tester) async {
        final pausedOnly = [
          _entry(
            'p1',
            title: 'Run tests',
            kind: AcpToolKind.execute,
            status: AcpToolStatus.paused,
            rawInput: 'command: flutter test',
          ),
          _entry(
            'p2',
            title: 'Analyze',
            kind: AcpToolKind.execute,
            status: AcpToolStatus.paused,
            rawInput: 'command: flutter analyze',
          ),
        ];

        await tester.pumpWidget(
          _wrap(AcpToolCallGroupView(entries: pausedOnly)),
        );
        await tester.pump();

        expect(find.byIcon(Icons.pause_circle_outline), findsOneWidget);
        expect(find.byIcon(Icons.check_rounded), findsNothing);
        expect(find.byIcon(Icons.schedule), findsNothing);
        expect(find.text('paused'), findsOneWidget);

        // Mixed completed + paused group also shows paused indicator and label.
        final completedAndPaused = [
          _entry('c1', title: 'Read', rawInput: 'path: lib/a.dart'),
          _entry(
            'p3',
            title: 'Edit',
            kind: AcpToolKind.edit,
            status: AcpToolStatus.paused,
            rawInput: 'path: lib/b.dart',
          ),
        ];
        await tester.pumpWidget(
          _wrap(AcpToolCallGroupView(entries: completedAndPaused)),
        );
        await tester.pump();

        expect(find.byIcon(Icons.pause_circle_outline), findsOneWidget);
        expect(find.byIcon(Icons.check_rounded), findsNothing);
        expect(find.text('paused'), findsOneWidget);
      },
    );
  });
}
