// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:convert';
import 'dart:ui' show Tristate;

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/domain/models/acp_attachment.dart';
import 'package:monkeyssh/domain/models/acp_authentication.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/terminal_theme.dart' show contrastRatio;
import 'package:monkeyssh/domain/services/acp_json_rpc_connection.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart';
import 'package:monkeyssh/presentation/widgets/acp_auth_method_sheet.dart';
import 'package:monkeyssh/presentation/widgets/acp_code_block.dart';
import 'package:monkeyssh/presentation/widgets/acp_diff.dart';
import 'package:monkeyssh/presentation/widgets/acp_inline_image.dart';
import 'package:monkeyssh/presentation/widgets/acp_markdown.dart';
import 'package:monkeyssh/presentation/widgets/acp_resource_chip.dart';
import 'package:monkeyssh/presentation/widgets/acp_thought.dart';
import 'package:monkeyssh/presentation/widgets/acp_tool_call.dart';
import 'package:monkeyssh/presentation/widgets/cursor_block.dart';

import '../helpers/test_png.dart';
import 'acp_attachment_strip_cases.dart';
import 'acp_concurrency_choice_cases.dart';
import 'acp_config_option_controls_cases.dart';
import 'acp_native_starting_view_cases.dart';
import 'acp_permission_surface_cases.dart';
import 'acp_slash_command_picker_cases.dart';
import 'acp_transcript_tools_cases.dart';
import 'acp_turn_recovery_cases.dart';

final _pngBytes = Uint8List.fromList([
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, //
  0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
  0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
  0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
  0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
  0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
  0x42, 0x60, 0x82,
]);

Widget wrap(Widget child) => MaterialApp(
  theme: FluttyTheme.dark,
  home: MediaQuery(
    data: const MediaQueryData(disableAnimations: true),
    child: Scaffold(body: SingleChildScrollView(child: child)),
  ),
);

// Pumps enough frames for the async header-inspection (ImageDescriptor) flow
// to settle to a ready/error state.
Future<void> settleImage(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 100));
  await tester.pump(const Duration(milliseconds: 100));
}

int _pngCrc(List<int> bytes) {
  var crc = 0xFFFFFFFF;
  for (final b in bytes) {
    crc ^= b;
    for (var i = 0; i < 8; i++) {
      crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB88320 : crc >> 1;
    }
  }
  return crc ^ 0xFFFFFFFF;
}

List<int> _be32(int v) => [
  (v >> 24) & 0xFF,
  (v >> 16) & 0xFF,
  (v >> 8) & 0xFF,
  v & 0xFF,
];

List<int> _pngChunk(String type, List<int> data) {
  final body = [...type.codeUnits, ...data];
  return [..._be32(data.length), ...body, ..._be32(_pngCrc(body))];
}

// Builds a structurally valid PNG whose IHDR declares [w]x[h]; the pixel data
// is intentionally minimal so only the header dimensions are meaningful.
Uint8List buildPng(int w, int h) => Uint8List.fromList([
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, //
  ..._pngChunk('IHDR', [..._be32(w), ..._be32(h), 8, 6, 0, 0, 0]),
  ..._pngChunk('IDAT', [0x78, 0x9C, 0x63, 0x00, 0x00, 0x00, 0x02, 0x00, 0x01]),
  ..._pngChunk('IEND', const []),
]);

void main() {
  group('acp_components', () {
    setUp(() {
      FluttyTheme.debugUseSystemFonts = true;
      clearAcpInlineImageCache();
    });
    tearDown(() => FluttyTheme.debugUseSystemFonts = false);

    group('AcpToolCallView', () {
      testWidgets('renders every status with compact icon and semantics', (
        tester,
      ) async {
        final semantics = tester.ensureSemantics();
        final expectations = <AcpToolStatus, (String?, IconData?, bool)>{
          AcpToolStatus.pending: ('pending', Icons.schedule, false),
          AcpToolStatus.running: ('running', null, true),
          AcpToolStatus.completed: (null, Icons.check_rounded, false),
          AcpToolStatus.failed: ('failed', Icons.error_outline, false),
          AcpToolStatus.cancelled: ('cancelled', Icons.cancel_outlined, false),
        };
        for (final entry in expectations.entries) {
          await tester.pumpWidget(
            wrap(
              AcpToolCallView(
                toolCall: AcpToolCall(
                  id: '1',
                  title: 'Run tests',
                  status: entry.key,
                ),
              ),
            ),
          );
          await tester.pump();
          final (label, icon, usesCursor) = entry.value;
          if (label != null) {
            expect(find.text(label), findsOneWidget);
          } else {
            expect(find.text('Completed'), findsNothing);
            expect(find.text('completed'), findsNothing);
          }
          if (icon != null) {
            expect(find.byIcon(icon), findsOneWidget);
          }
          expect(
            find.byType(CursorBlock),
            usesCursor ? findsOneWidget : findsNothing,
          );
          // Active calls without output/terminal/diffs stay collapsed.
          expect(find.textContaining('result: …'), findsNothing);
          expect(
            tester.getSize(find.byType(AcpToolCallView)).height,
            closeTo(44, 0.1),
          );
          expect(
            tester.getSemantics(find.byType(AcpToolCallView)).label,
            contains('Run tests, ${entry.key.label}'),
          );
        }
        semantics.dispose();
      });

      testWidgets('exposes conditional button/tap/expanded semantics', (
        tester,
      ) async {
        final semantics = tester.ensureSemantics();
        await tester.pumpWidget(
          wrap(
            AcpToolCallView(
              toolCall: AcpToolCall(
                id: 'expandable',
                title: 'Read file',
                status: AcpToolStatus.completed,
                rawInput: 'path: pubspec.yaml',
                rawOutput: 'name: monkeyssh',
              ),
            ),
          ),
        );
        await tester.pump();

        expect(
          tester.getSemantics(find.byType(AcpToolCallView)),
          isSemantics(isButton: true, isExpanded: false, hasTapAction: true),
        );
        expect(find.textContaining('name: monkeyssh'), findsNothing);

        final expandableNode = find.semantics.byLabel(
          'Read file, pubspec.yaml, Completed',
        );
        tester.semantics.tap(expandableNode);
        await tester.pump();
        expect(find.textContaining('name: monkeyssh'), findsOneWidget);
        expect(
          tester.getSemantics(find.byType(AcpToolCallView)),
          isSemantics(isButton: true, isExpanded: true, hasTapAction: true),
        );

        tester.semantics.tap(expandableNode);
        await tester.pump();
        expect(find.textContaining('name: monkeyssh'), findsNothing);
        expect(
          tester.getSemantics(find.byType(AcpToolCallView)),
          isSemantics(isButton: true, isExpanded: false, hasTapAction: true),
        );

        await tester.pumpWidget(
          wrap(
            AcpToolCallView(
              toolCall: AcpToolCall(
                id: 'diff-semantics',
                title: 'Edit file',
                kind: AcpToolKind.edit,
                status: AcpToolStatus.completed,
                diffs: const [
                  AcpDiff(
                    path: 'lib/a.dart',
                    unifiedDiff: '@@ -1 +1,2 @@\n-old\n+new1\n+new2',
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pump();
        expect(
          tester.getSemantics(find.byType(AcpToolCallView)).label,
          'Edit file, lib/a.dart, +2 -1, Completed',
        );

        await tester.pumpWidget(
          wrap(
            AcpToolCallView(
              toolCall: AcpToolCall(
                id: 'no-details',
                title: 'Ping server',
                status: AcpToolStatus.completed,
              ),
            ),
          ),
        );
        await tester.pump();

        final noDetailsSemantics = tester.getSemantics(
          find.byType(AcpToolCallView),
        );
        expect(
          noDetailsSemantics,
          isSemantics(isButton: false, hasTapAction: false),
        );
        expect(
          noDetailsSemantics.getSemanticsData().flagsCollection.isExpanded,
          Tristate.none,
        );
        semantics.dispose();
      });

      testWidgets('expands to show input and output', (tester) async {
        await tester.pumpWidget(
          wrap(
            AcpToolCallView(
              toolCall: AcpToolCall(
                id: '1',
                title: 'Read file',
                status: AcpToolStatus.completed,
                rawInput: 'path: pubspec.yaml',
                rawOutput: 'name: monkeyssh',
              ),
            ),
          ),
        );
        await tester.pump();
        // Collapsed initially with single-line target preview.
        expect(
          find.textContaining('pubspec.yaml', findRichText: true),
          findsOneWidget,
        );
        expect(find.textContaining('input:'), findsNothing);

        await tester.tap(find.textContaining('Read file', findRichText: true));
        await tester.pump();
        expect(
          find.textContaining(
            'input:\n  path: pubspec.yaml\nresult:\n  name: monkeyssh',
          ),
          findsOneWidget,
        );
      });

      testWidgets(
        'auto-expands only when output arrives and collapses when finished',
        (tester) async {
          Widget build(AcpToolStatus firstStatus, {String? firstOutput}) =>
              wrap(
                Column(
                  children: [
                    AcpToolCallView(
                      key: const ValueKey('first-tool'),
                      toolCall: AcpToolCall(
                        id: 'first',
                        title: 'Search files',
                        status: firstStatus,
                        rawInput: 'query: TODO',
                        rawOutput: firstOutput,
                      ),
                    ),
                    AcpToolCallView(
                      key: const ValueKey('second-tool'),
                      toolCall: AcpToolCall(
                        id: 'second',
                        title: 'Run tests',
                        status: AcpToolStatus.running,
                        rawInput: 'command: flutter test',
                      ),
                    ),
                  ],
                ),
              );

          await tester.pumpWidget(build(AcpToolStatus.running));
          // Active tools without output stay collapsed with compact previews.
          expect(
            find.textContaining('TODO', findRichText: true),
            findsOneWidget,
          );
          expect(
            find.textContaining('flutter test', findRichText: true),
            findsOneWidget,
          );
          expect(find.textContaining('result: …'), findsNothing);
          expect(find.byType(CursorBlock), findsNWidgets(2));

          await tester.pumpWidget(
            build(AcpToolStatus.running, firstOutput: 'matches: 3'),
          );
          // Remains collapsed during the dwell window so sub-second calls do
          // not flash open and shut.
          await tester.pump(const Duration(milliseconds: 100));
          expect(find.textContaining('matches: 3'), findsNothing);

          await tester.pump(kAcpToolAutoExpandDelay);
          expect(find.textContaining('matches: 3'), findsOneWidget);
          expect(find.textContaining('result: …'), findsNothing);

          await tester.pumpWidget(
            build(AcpToolStatus.completed, firstOutput: 'matches: 3'),
          );
          await tester.pump();
          expect(find.textContaining('matches: 3'), findsNothing);
          expect(
            find.textContaining('TODO', findRichText: true),
            findsOneWidget,
          );
          expect(find.byType(CursorBlock), findsOneWidget);

          await tester.tap(
            find.textContaining('Search files', findRichText: true),
          );
          await tester.pump();
          expect(find.textContaining('matches: 3'), findsOneWidget);
        },
      );

      testWidgets('bounds live output to a recent repaint window', (
        tester,
      ) async {
        final output = List.generate(
          200,
          (index) => 'line $index ${'x' * 80}',
        ).join('\n');
        await tester.pumpWidget(
          wrap(
            AcpToolCallView(
              toolCall: AcpToolCall(
                id: 'stream',
                title: 'Long-running command',
                status: AcpToolStatus.running,
                rawOutput: output,
              ),
            ),
          ),
        );
        await tester.pump();

        final streamText = tester
            .widgetList<SelectableText>(find.byType(SelectableText))
            .single
            .data!;
        expect(streamText.length, lessThan(5000));
        expect(streamText, startsWith('result:\n  …'));
        expect(streamText, contains('line 199'));
        expect(streamText, isNot(contains('line 0 ')));
        expect(streamText, isNot(contains('line 180 ')));
      });

      testWidgets('renders locations and fires open callback', (tester) async {
        AcpToolLocation? opened;
        await tester.pumpWidget(
          wrap(
            AcpToolCallView(
              initiallyExpanded: true,
              onOpenLocation: (loc) => opened = loc,
              toolCall: AcpToolCall(
                id: '1',
                title: 'Edit',
                status: AcpToolStatus.completed,
                locations: const [
                  AcpToolLocation(path: 'lib/main.dart', line: 42),
                ],
              ),
            ),
          ),
        );
        await tester.pump();
        // The single-line header preview and expanded location row share the
        // target text; the expanded row remains independently tappable.
        expect(
          find.textContaining('lib/main.dart:42', findRichText: true),
          findsNWidgets(2),
        );
        await tester.tap(find.text('lib/main.dart:42'));
        expect(opened?.path, 'lib/main.dart');
        expect(opened?.line, 42);
      });

      testWidgets('shows diff tally and respects grouped mode', (tester) async {
        await tester.pumpWidget(
          wrap(
            AcpToolCallView(
              toolCall: AcpToolCall(
                id: 'diff-1',
                title: 'Edit file',
                kind: AcpToolKind.edit,
                status: AcpToolStatus.completed,
                diffs: const [
                  AcpDiff(
                    path: 'lib/a.dart',
                    unifiedDiff: '@@ -1 +1,2 @@\n-old\n+new1\n+new2',
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.text('+2 -1'), findsOneWidget);
        // The card frame's fill and outline; the tally adds no pill.
        expect(find.byType(DecoratedBox), findsNWidgets(2));

        await tester.pumpWidget(
          wrap(
            AcpToolCallView(
              grouped: true,
              autoExpandWhenActive: false,
              toolCall: AcpToolCall(
                id: 'run-1',
                title: 'Run tests',
                kind: AcpToolKind.execute,
                status: AcpToolStatus.running,
                rawOutput: 'pass',
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.byType(CursorBlock), findsNothing);
        expect(find.byIcon(Icons.sync), findsOneWidget);
        expect(find.textContaining('pass'), findsNothing);
      });

      testWidgets('keeps YAML list output monospaced instead of Markdown', (
        tester,
      ) async {
        await tester.pumpWidget(
          wrap(
            AcpToolCallView(
              initiallyExpanded: true,
              toolCall: AcpToolCall(
                id: 'yaml',
                title: 'Batch',
                status: AcpToolStatus.completed,
                rawOutput: 'calls:\n  - tool: grep\n    status: completed',
                rawOutputIsStructured: true,
              ),
            ),
          ),
        );
        await tester.pump();

        expect(find.byType(AcpMarkdown), findsNothing);
        expect(find.textContaining('tool: grep'), findsOneWidget);
      });

      testWidgets('renders rich Markdown and fenced code tool results', (
        tester,
      ) async {
        await tester.pumpWidget(
          wrap(
            AcpToolCallView(
              initiallyExpanded: true,
              toolCall: AcpToolCall(
                id: 'rich',
                title: 'Analyze',
                status: AcpToolStatus.completed,
                rawOutput:
                    '''
**Summary**

```dart
void main() {}
```
'''
                        .trim(),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(find.byType(AcpMarkdown), findsOneWidget);
        expect(find.byType(AcpCodeBlock), findsOneWidget);
        expect(find.text('Summary'), findsOneWidget);
        expect(find.textContaining('void main()'), findsOneWidget);
      });

      testWidgets('quick active tool call with diff never auto-expands and collapses '
          'without flashing an empty box', (tester) async {
        var clock = DateTime(2026, 12, 4, 19);
        AcpToolCall editCall(AcpToolStatus status) => AcpToolCall(
          id: 'quick-edit',
          title: 'Editing turns.mjs',
          kind: AcpToolKind.edit,
          status: status,
          startedAt: DateTime(2026, 12, 4, 19),
          diffs: const [
            AcpDiff(
              path: 'harness/turns.mjs',
              unifiedDiff: '@@ -1 +1,2 @@\n-old line\n+new line 1\n+new line 2',
            ),
          ],
        );

        Widget buildCall(AcpToolCall call, {bool disableAnimations = false}) =>
            MaterialApp(
              theme: FluttyTheme.dark,
              home: MediaQuery(
                data: MediaQueryData(disableAnimations: disableAnimations),
                child: Scaffold(
                  body: SingleChildScrollView(
                    child: AcpToolCallView(toolCall: call, now: () => clock),
                  ),
                ),
              ),
            );

        // Mount a freshly started pending edit that already carries a diff.
        await tester.pumpWidget(buildCall(editCall(AcpToolStatus.pending)));
        await tester.pump();
        final collapsedHeight = tester
            .getSize(find.byType(AcpToolCallView))
            .height;
        expect(find.byType(AcpDiffView), findsNothing);

        // Finishes after 92ms: never auto-expands, height stays rock-steady.
        clock = clock.add(const Duration(milliseconds: 92));
        await tester.pump(const Duration(milliseconds: 92));
        expect(find.byType(AcpDiffView), findsNothing);
        expect(
          tester.getSize(find.byType(AcpToolCallView)).height,
          closeTo(collapsedHeight, 0.1),
        );

        await tester.pumpWidget(buildCall(editCall(AcpToolStatus.completed)));
        await tester.pump(kAcpToolAutoExpandDelay);
        expect(find.byType(AcpDiffView), findsNothing);
        expect(
          tester.getSize(find.byType(AcpToolCallView)).height,
          closeTo(collapsedHeight, 0.1),
        );

        // A long-running tool auto-expands once it crosses the dwell delay,
        // and keeps its diff mounted while sliding shut on completion (no
        // empty box mid-collapse).
        final longStart = clock;
        AcpToolCall longEdit(AcpToolStatus status) => AcpToolCall(
          id: 'long-edit',
          title: 'Editing harness.mjs',
          kind: AcpToolKind.edit,
          status: status,
          startedAt: longStart,
          diffs: const [
            AcpDiff(
              path: 'harness/harness.mjs',
              unifiedDiff: '@@ -1 +1,2 @@\n-before\n+after 1\n+after 2',
            ),
          ],
        );

        await tester.pumpWidget(buildCall(longEdit(AcpToolStatus.running)));
        await tester.pump();
        expect(find.byType(AcpDiffView), findsNothing);

        clock = clock.add(kAcpToolAutoExpandDelay);
        await tester.pump(kAcpToolAutoExpandDelay);
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.byType(AcpDiffView), findsOneWidget);

        await tester.pumpWidget(buildCall(longEdit(AcpToolStatus.completed)));
        await tester.pump();
        // Mid-collapse (75ms of 150ms): diff is still rendered while shrinking.
        await tester.pump(const Duration(milliseconds: 75));
        expect(find.byType(AcpDiffView), findsOneWidget);
        // Once collapsed, the diff unmounts cleanly.
        await tester.pump(const Duration(milliseconds: 120));
        expect(find.byType(AcpDiffView), findsNothing);
      });

      testWidgets('renders a unified diff inside a tool call', (tester) async {
        await tester.pumpWidget(
          wrap(
            AcpToolCallView(
              initiallyExpanded: true,
              toolCall: AcpToolCall(
                id: '1',
                title: 'Apply patch',
                kind: AcpToolKind.edit,
                status: AcpToolStatus.completed,
                diffs: const [
                  AcpDiff(
                    path: 'lib/a.dart',
                    unifiedDiff:
                        '@@ -1,2 +1,2 @@\n-old line\n+new line\n context',
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.byType(AcpDiffView), findsOneWidget);
        expect(find.text('-old line'), findsOneWidget);
        expect(find.text('+new line'), findsOneWidget);
      });
    });

    group('AcpDiffView', () {
      testWidgets('shows path header and diff lines', (tester) async {
        await tester.pumpWidget(
          wrap(
            const AcpDiffView(
              diff: AcpDiff(
                path: 'src/file.ts',
                unifiedDiff: '@@ -1 +1 @@\n-a\n+b',
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.text('src/file.ts'), findsOneWidget);
        expect(find.text('-a'), findsOneWidget);
        expect(find.text('+b'), findsOneWidget);
      });

      testWidgets('reads --- and +++ inside a hunk as changed lines', (
        tester,
      ) async {
        Color? rowTint(String line) => tester
            .widget<Container>(
              find
                  .ancestor(
                    of: find.text(line),
                    matching: find.byType(Container),
                  )
                  .first,
            )
            .color;

        // A deleted SQL comment and an added `++counter;`, then a second
        // file whose headers follow the first hunk's last counted line.
        await tester.pumpWidget(
          wrap(
            const AcpDiffView(
              diff: AcpDiff(
                path: 'q.sql',
                unifiedDiff:
                    '--- a/q.sql\n+++ b/q.sql\n@@ -1,2 +1,2 @@\n'
                    '--- old comment\n+++counter;\n x\n'
                    'diff --git a/r b/r\n--- a/r\n+++ b/r\n@@ -1 +1 @@\n-r\n+s',
              ),
            ),
          ),
        );
        await tester.pump();
        expect(rowTint('--- old comment'), isNotNull);
        expect(rowTint('+++counter;'), isNotNull);
        expect(rowTint(' x'), isNull);
        for (final header in ['--- a/q.sql', '+++ b/q.sql', '--- a/r']) {
          expect(rowTint(header), isNull, reason: header);
        }
        expect(rowTint('-r'), isNotNull);

        // A hunk body with no headers at all, as the working tree sheet
        // shows it.
        await tester.pumpWidget(
          wrap(
            const AcpDiffView(
              bodyOnly: true,
              diff: AcpDiff(
                path: '@@ -1,2 +1,2 @@',
                unifiedDiff: '--- markdown rule\n+++i;\n kept',
              ),
            ),
          ),
        );
        await tester.pump();
        expect(rowTint('--- markdown rule'), isNotNull);
        expect(rowTint('+++i;'), isNotNull);
        expect(rowTint(' kept'), isNull);
      });
    });

    group('AcpThoughtView', () {
      testWidgets('shimmers only while streaming with motion enabled', (
        tester,
      ) async {
        const label = 'Checking the build';
        const captureKey = ValueKey('thought-card');
        Future<void> show({
          bool reduceMotion = false,
          AcpStreamStatus status = AcpStreamStatus.streaming,
        }) => tester.pumpWidget(
          wrap(
            MediaQuery(
              data: MediaQueryData(disableAnimations: reduceMotion),
              child: RepaintBoundary(
                key: captureKey,
                child: AcpThoughtView(
                  entry: AcpThoughtEntry(
                    id: 'th1',
                    markdown: label,
                    status: status,
                  ),
                ),
              ),
            ),
          ),
        );

        Future<Uint8List> pixels() async {
          final bytes = await tester.runAsync(() async {
            final image = await captureImage(
              tester.element(find.byKey(captureKey)),
            );
            try {
              return (await image.toByteData())!.buffer.asUint8List();
            } finally {
              image.dispose();
            }
          });
          return bytes!;
        }

        Future<void> expectStaticLabel() async {
          await tester.pumpAndSettle();
          final before = await pixels();
          await tester.pump(const Duration(milliseconds: 500));
          expect(await pixels(), orderedEquals(before));
        }

        await show();
        final before = await pixels();
        await tester.pump(const Duration(milliseconds: 450));
        final firstPass = await pixels();
        await tester.pump(const Duration(milliseconds: 900));
        expect(firstPass, isNot(orderedEquals(before)));
        expect(await pixels(), isNot(orderedEquals(firstPass)));

        await show(reduceMotion: true);
        await expectStaticLabel();

        await show();
        await show(status: AcpStreamStatus.complete);
        await expectStaticLabel();
      });

      testWidgets('collapsed by default and expands on tap', (tester) async {
        await tester.pumpWidget(
          wrap(
            const AcpThoughtView(
              entry: AcpThoughtEntry(
                id: 'th1',
                markdown: 'secret reasoning here',
                title: 'Analysis',
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.text('Analysis'), findsOneWidget);
        expect(find.text('secret reasoning here'), findsNothing);

        await tester.tap(find.text('Analysis'));
        await tester.pump();
        expect(find.text('secret reasoning here'), findsOneWidget);
      });

      testWidgets(
        'falls back to Thinking… while streaming with empty content and '
        'Thought when complete',
        (tester) async {
          await tester.pumpWidget(
            wrap(
              const AcpThoughtView(
                entry: AcpThoughtEntry(
                  id: 'th1',
                  markdown: '   \n---',
                  status: AcpStreamStatus.streaming,
                ),
              ),
            ),
          );
          await tester.pump();
          expect(find.text('Thinking…'), findsOneWidget);

          await tester.pumpWidget(
            wrap(
              const AcpThoughtView(
                entry: AcpThoughtEntry(id: 'th1', markdown: ''),
              ),
            ),
          );
          await tester.pump();
          expect(find.text('Thought'), findsOneWidget);
        },
      );

      testWidgets(
        'streams live single-line summary beside brain icon without Thinking '
        'prefix and settles on opening summary when complete',
        (tester) async {
          await tester.pumpWidget(
            wrap(
              const AcpThoughtView(
                entry: AcpThoughtEntry(
                  id: 'th1',
                  markdown: '**Inspecting `acp_thought.dart`**',
                  status: AcpStreamStatus.streaming,
                ),
              ),
            ),
          );
          await tester.pump();
          expect(find.byIcon(Icons.psychology_outlined), findsOneWidget);
          expect(find.text('Inspecting acp_thought.dart'), findsOneWidget);
          expect(find.textContaining('Thinking'), findsNothing);

          await tester.pumpWidget(
            wrap(
              const AcpThoughtView(
                entry: AcpThoughtEntry(
                  id: 'th1',
                  markdown:
                      '**Inspecting `acp_thought.dart`**\n\n'
                      'Checking contrast in `theme.dart`.',
                  status: AcpStreamStatus.streaming,
                ),
              ),
            ),
          );
          await tester.pump();
          expect(find.text('Checking contrast in theme.dart.'), findsOneWidget);

          await tester.pumpWidget(
            wrap(
              const AcpThoughtView(
                entry: AcpThoughtEntry(
                  id: 'th1',
                  markdown:
                      '**Inspecting `acp_thought.dart`**\n\n'
                      'Checking contrast in `theme.dart`.',
                ),
              ),
            ),
          );
          await tester.pump();
          expect(find.text('Inspecting acp_thought.dart'), findsOneWidget);

          await tester.tap(find.text('Inspecting acp_thought.dart'));
          await tester.pump();
          final header = find.byType(InkWell);
          expect(
            find.descendant(of: header, matching: find.text('Thinking')),
            findsOneWidget,
          );
          expect(
            find.descendant(
              of: header,
              matching: find.text('Inspecting acp_thought.dart'),
            ),
            findsNothing,
          );

          await tester.tap(find.text('Thinking'));
          await tester.pump();
          expect(
            find.descendant(
              of: header,
              matching: find.text('Inspecting acp_thought.dart'),
            ),
            findsOneWidget,
          );
        },
      );

      testWidgets(
        'uses Thinking… header when an active streaming thought is expanded',
        (tester) async {
          await tester.pumpWidget(
            wrap(
              const AcpThoughtView(
                entry: AcpThoughtEntry(
                  id: 'th1',
                  markdown: 'Checking contrast in `theme.dart`.',
                  status: AcpStreamStatus.streaming,
                ),
              ),
            ),
          );
          await tester.pump();
          expect(find.text('Checking contrast in theme.dart.'), findsOneWidget);

          await tester.tap(find.text('Checking contrast in theme.dart.'));
          await tester.pump();
          final header = find.byType(InkWell);
          expect(
            find.descendant(of: header, matching: find.text('Thinking…')),
            findsOneWidget,
          );
          expect(
            find.descendant(
              of: header,
              matching: find.text('Checking contrast in theme.dart.'),
            ),
            findsNothing,
          );
        },
      );

      testWidgets(
        'styles summary as single-line italicized lower-contrast text',
        (tester) async {
          for (final theme in [FluttyTheme.dark, FluttyTheme.light]) {
            await tester.pumpWidget(
              MaterialApp(
                key: ValueKey(theme.brightness),
                theme: theme,
                home: const MediaQuery(
                  data: MediaQueryData(disableAnimations: true),
                  child: Scaffold(
                    body: AcpThoughtView(
                      entry: AcpThoughtEntry(
                        id: 'th1',
                        markdown: 'Checking the header styling and contrast',
                        status: AcpStreamStatus.streaming,
                      ),
                    ),
                  ),
                ),
              ),
            );
            await tester.pump();

            final textWidget = tester.widget<Text>(
              find.text('Checking the header styling and contrast'),
            );
            expect(textWidget.maxLines, 1);
            expect(textWidget.overflow, TextOverflow.ellipsis);
            expect(textWidget.style?.fontStyle, FontStyle.italic);

            final bg = theme.colorScheme.surfaceContainerHighest;
            final fullInk = Color.alphaBlend(theme.colorScheme.onSurface, bg);
            final headerColor = textWidget.style!.color!;
            expect(
              contrastRatio(headerColor, bg),
              lessThan(contrastRatio(fullInk, bg)),
            );
            expect(contrastRatio(headerColor, bg), greaterThanOrEqualTo(4.5));
          }
        },
      );

      test('acpThoughtSummary cleans markdown and tracks live progress', () {
        expect(acpThoughtSummary(''), isNull);
        expect(acpThoughtSummary('  \n---\n***\n'), isNull);
        expect(
          acpThoughtSummary(
            '### [Checking `acp_thought.dart`](lib/acp_thought.dart) ###',
          ),
          'Checking acp_thought.dart',
        );
        expect(
          acpThoughtSummary('> - [x] _Inspecting_ **layout** and `2 * 3`'),
          'Inspecting layout and 2 * 3',
        );
        expect(
          acpThoughtSummary(
            '![](data:image/png;base64,AAAA\nReviewing screenshot',
            streaming: true,
          ),
          'Reviewing screenshot',
        );
        expect(
          acpThoughtSummary(
            'Checking screenshot\n\n![](data:image/png;base64,\nQUFB)',
            streaming: true,
          ),
          'Checking screenshot',
        );
        expect(
          acpThoughtSummary(
            'Checking screenshot\n\n![](data:image/png;base64,\nQUFB',
            streaming: true,
          ),
          'Checking screenshot',
        );
        expect(
          acpThoughtSummary(
            'Checking screenshot\n\n![diagram](data:image/png;base64,\nQUFB)',
            streaming: true,
          ),
          'diagram',
        );
        expect(
          acpThoughtSummary('Inspecting `__init__.py` and `a**b`'),
          'Inspecting __init__.py and a**b',
        );
        expect(
          acpThoughtSummary(
            '**Checking** `__init__.py` with `~~raw~~` and `fn[x](y)`',
          ),
          'Checking __init__.py with ~~raw~~ and fn[x](y)',
        );
        expect(
          acpThoughtSummary('Reading `__init__.py', streaming: true),
          'Reading __init__.py',
        );
        expect(
          acpThoughtSummary('Running ``a`b**c`` now'),
          'Running a`b**c now',
        );
        expect(
          acpThoughtSummary(
            'Let me inspect the style:\n\n```dart\nfinal x = 1;\n```',
            streaming: true,
          ),
          'Let me inspect the style:',
        );
        expect(
          acpThoughtSummary('```dart\nfinal x = 1;\n```', streaming: true),
          'final x = 1;',
        );
        expect(
          acpThoughtSummary(
            'Let me inspect lib/presentation/widgets/acp_thought.dart first. '
            'Now checking theme contrast in lib/app/theme.dart.',
            streaming: true,
          ),
          'Now checking theme contrast in lib/app/theme.dart.',
        );
        expect(
          acpThoughtSummary(
            'Let me inspect lib/presentation/widgets/acp_thought.dart first. I',
            streaming: true,
          ),
          'Let me inspect lib/presentation/widgets/acp_thought.dart first.',
        );
        // Lines without words, open fences and earlier prose.
        expect(
          acpThoughtSummary(
            'First line\n\nThen this one\n\n---\n| - | - |\n> \n',
            streaming: true,
          ),
          'Then this one',
        );
        expect(
          acpThoughtSummary(
            'Before\n~~~~\ncode\n~~~\n```\n~~~~\n# \n   ```sh\nls\n',
            streaming: true,
          ),
          'Before',
        );
        expect(
          acpThoughtSummary('```\nfirst\nlast\n\n```\n---\n', streaming: true),
          'last',
        );
        expect(acpThoughtSummary('```\n---\n', streaming: true), isNull);
      });
    });

    group('AcpInlineImage', () {
      testWidgets('renders in-memory bytes', (tester) async {
        await tester.pumpWidget(
          wrap(AcpInlineImage(image: AcpImageContent(bytes: _pngBytes))),
        );
        await settleImage(tester);
        expect(find.byType(Image), findsOneWidget);
      });

      testWidgets('decodes a data URI', (tester) async {
        const dataUri =
            'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwC'
            'AAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=';
        await tester.pumpWidget(
          wrap(AcpInlineImage(image: AcpImageContent(uri: dataUri))),
        );
        await settleImage(tester);
        expect(find.byType(Image), findsOneWidget);
      });

      testWidgets('shows placeholder when a network image has no resolver', (
        tester,
      ) async {
        await tester.pumpWidget(
          wrap(
            AcpInlineImage(
              image: AcpImageContent(
                uri: 'https://example.com/a.png',
                label: 'remote diagram',
              ),
            ),
          ),
        );
        await tester.pump();
        expect(find.byType(Image), findsNothing);
        expect(find.text('remote diagram'), findsOneWidget);
      });

      testWidgets('uses the resolver for file/network images', (tester) async {
        var called = false;
        await tester.pumpWidget(
          wrap(
            AcpInlineImage(
              image: AcpImageContent(uri: 'file:///tmp/a.png'),
              resolver: (image) async {
                called = true;
                return _pngBytes;
              },
            ),
          ),
        );
        await settleImage(tester);
        expect(called, isTrue);
        expect(find.byType(Image), findsOneWidget);
      });

      testWidgets('shows an error placeholder when resolver returns null', (
        tester,
      ) async {
        await tester.pumpWidget(
          wrap(
            AcpInlineImage(
              image: AcpImageContent(uri: 'file:///tmp/a.png'),
              resolver: (image) async => null,
            ),
          ),
        );
        await settleImage(tester);
        expect(find.text('Image failed to load'), findsOneWidget);
        expect(
          tester.getSize(find.byType(AcpInlineImage)).height,
          lessThan(80),
          reason:
              'failed images must not reserve a large blank transcript area',
        );
      });

      testWidgets('fires tap callback', (tester) async {
        AcpImageContent? tapped;
        // A network image without a resolver renders a fixed-size placeholder,
        // giving a stable, decode-independent tap target.
        final image = AcpImageContent(
          uri: 'https://example.com/a.png',
          label: 'diagram',
        );
        await tester.pumpWidget(
          wrap(AcpInlineImage(image: image, onTap: (i) => tapped = i)),
        );
        await tester.pump();
        await tester.tap(find.byType(AcpInlineImage));
        expect(tapped, image);
      });

      testWidgets('rejects oversized in-memory bytes before decode', (
        tester,
      ) async {
        await tester.pumpWidget(
          wrap(
            AcpInlineImage(
              image: AcpImageContent(
                bytes: Uint8List.fromList(List<int>.filled(64, 0)),
              ),
              maxBytes: 8,
            ),
          ),
        );
        await tester.pump();
        expect(find.byType(Image), findsNothing);
        expect(find.text('Image too large to display'), findsOneWidget);
      });

      testWidgets('rejects an oversized data URI', (tester) async {
        const dataUri =
            'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwC'
            'AAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=';
        await tester.pumpWidget(
          wrap(
            AcpInlineImage(
              image: AcpImageContent(dataUri: dataUri, uri: '/tmp/large.png'),
              maxBytes: 8,
              resolver: (_) =>
                  fail('An oversized image must not trigger a file read'),
            ),
          ),
        );
        await tester.pump();
        expect(find.byType(Image), findsNothing);
        expect(find.text('Image too large to display'), findsOneWidget);
      });

      testWidgets('rejects a non-positive decode hint', (tester) async {
        await tester.pumpWidget(
          wrap(
            AcpInlineImage(
              image: AcpImageContent(bytes: _pngBytes, decodeWidth: -1),
            ),
          ),
        );
        await settleImage(tester);
        expect(find.byType(Image), findsNothing);
        expect(find.text('Image failed to load'), findsOneWidget);
      });

      testWidgets('bounds both decode dimensions for a tall image', (
        tester,
      ) async {
        await tester.pumpWidget(
          wrap(
            AcpInlineImage(image: AcpImageContent(bytes: buildPng(2, 20000))),
          ),
        );
        await settleImage(tester);
        final image = tester.widget<Image>(find.byType(Image));
        final resize = image.image as ResizeImage;
        expect(resize.width, lessThanOrEqualTo(kAcpMaxImageDecodeDimension));
        expect(resize.height, lessThanOrEqualTo(kAcpMaxImageDecodeDimension));
        // Longer (height) edge is bounded to the default budget; aspect ratio is
        // preserved, so the short edge shrinks accordingly.
        expect(resize.height, kAcpDefaultImageDecodeDimension);
        expect(resize.width, 1);
        expect(
          resize.width! * resize.height!,
          lessThanOrEqualTo(kAcpMaxImageDecodePixels),
        );
      });

      testWidgets('bounds both decode dimensions for a wide image', (
        tester,
      ) async {
        await tester.pumpWidget(
          wrap(
            AcpInlineImage(image: AcpImageContent(bytes: buildPng(20000, 2))),
          ),
        );
        await settleImage(tester);
        final image = tester.widget<Image>(find.byType(Image));
        final resize = image.image as ResizeImage;
        expect(resize.width, kAcpDefaultImageDecodeDimension);
        expect(resize.height, 1);
        expect(
          resize.width! * resize.height!,
          lessThanOrEqualTo(kAcpMaxImageDecodePixels),
        );
      });

      testWidgets('rejects decompression-bomb dimensions', (tester) async {
        await tester.pumpWidget(
          wrap(
            AcpInlineImage(
              image: AcpImageContent(bytes: buildPng(100000, 100000)),
            ),
          ),
        );
        await settleImage(tester);
        expect(find.byType(Image), findsNothing);
        expect(find.text('Image too large to display'), findsOneWidget);
      });

      testWidgets('applies a bounded default decode dimension without hints', (
        tester,
      ) async {
        // A 512x512 source is bounded by the default budget without upscaling.
        await tester.pumpWidget(
          wrap(
            AcpInlineImage(image: AcpImageContent(bytes: buildPng(2000, 1000))),
          ),
        );
        await settleImage(tester);
        final image = tester.widget<Image>(find.byType(Image));
        expect(image.image, isA<ResizeImage>());
        final resize = image.image as ResizeImage;
        expect(resize.width, kAcpDefaultImageDecodeDimension);
        expect(resize.height, kAcpDefaultImageDecodeDimension ~/ 2);
      });

      testWidgets('caps an oversized decode hint', (tester) async {
        await tester.pumpWidget(
          wrap(
            AcpInlineImage(
              image: AcpImageContent(
                bytes: buildPng(8000, 8000),
                decodeWidth: 999999,
              ),
            ),
          ),
        );
        await settleImage(tester);
        final image = tester.widget<Image>(find.byType(Image));
        final resize = image.image as ResizeImage;
        expect(resize.width, lessThanOrEqualTo(kAcpMaxImageDecodeDimension));
        expect(resize.height, lessThanOrEqualTo(kAcpMaxImageDecodeDimension));
        expect(
          resize.width! * resize.height!,
          lessThanOrEqualTo(kAcpMaxImageDecodePixels),
        );
      });

      group('keeps its size', () {
        Future<void> pumpLoose(
          WidgetTester tester,
          AcpImageContent image, {
          AcpImageResolver? resolver,
        }) => tester.pumpWidget(
          wrap(
            Align(
              alignment: Alignment.topLeft,
              child: AcpInlineImage(image: image, resolver: resolver),
            ),
          ),
        );

        Size imageSize(WidgetTester tester) =>
            tester.getSize(find.byType(AcpInlineImage));

        testWidgets('from the header, before the bitmap decodes', (
          tester,
        ) async {
          await pumpLoose(
            tester,
            AcpImageContent(bytes: buildTestPng(400, 800)),
          );
          await settleImage(tester);
          expect(find.byType(Image), findsOneWidget);
          // Scaled down to the 260 px height limit, never up.
          expect(imageSize(tester), const Size(130, 260));

          await pumpLoose(tester, AcpImageContent(bytes: buildTestPng(40, 20)));
          await settleImage(tester);
          expect(imageSize(tester), const Size(40, 20));
        });

        testWidgets('while a file image it showed loads again', (tester) async {
          final image = AcpImageContent(uri: 'file:///tmp/shot.png');
          await pumpLoose(
            tester,
            image,
            resolver: (_) async => buildTestPng(400, 800),
          );
          await settleImage(tester);
          expect(imageSize(tester), const Size(130, 260));

          await tester.pumpWidget(wrap(const SizedBox.shrink()));
          final reload = Completer<Uint8List?>();
          await pumpLoose(
            tester,
            AcpImageContent(uri: 'file:///tmp/shot.png'),
            resolver: (_) => reload.future,
          );
          await tester.pump();
          expect(find.byType(CircularProgressIndicator), findsOneWidget);
          expect(imageSize(tester), const Size(130, 260));

          // An image it has not shown yet keeps the generic placeholder.
          await pumpLoose(
            tester,
            AcpImageContent(uri: 'file:///tmp/other.png'),
            resolver: (_) => Completer<Uint8List?>().future,
          );
          await tester.pump();
          expect(imageSize(tester), const Size(360, 120));
          reload.complete(null);
        });

        testWidgets('and shows an in-memory image it showed at once', (
          tester,
        ) async {
          final image = AcpImageContent(bytes: buildTestPng(400, 800));
          await pumpLoose(tester, image);
          await settleImage(tester);

          await tester.pumpWidget(wrap(const SizedBox.shrink()));
          await pumpLoose(tester, image);
          expect(find.byType(CircularProgressIndicator), findsNothing);
          expect(find.byType(Image), findsOneWidget);
          expect(imageSize(tester), const Size(130, 260));
        });

        testWidgets('until the bitmap fails, then shows the error row', (
          tester,
        ) async {
          // The header is readable but the pixel data is not, and the image
          // box is too small for the error row.
          await pumpLoose(tester, AcpImageContent(bytes: buildPng(40, 20)));
          await settleImage(tester);
          expect(imageSize(tester), const Size(40, 20));

          for (
            var attempt = 0;
            attempt < 100 && find.byType(Image).evaluate().isNotEmpty;
            attempt++
          ) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 10)),
            );
            await tester.pump();
          }

          expect(find.byType(Image), findsNothing);
          expect(find.text('Image failed to load'), findsOneWidget);
          expect(imageSize(tester).height, greaterThan(20));
          expect(tester.takeException(), isNull);
        });
      });

      testWidgets('stale resolver completion cannot overwrite a newer image', (
        tester,
      ) async {
        final slow = Completer<Uint8List?>();
        await tester.pumpWidget(
          wrap(
            AcpInlineImage(
              image: AcpImageContent(uri: 'file:///a.png'),
              resolver: (image) => slow.future,
            ),
          ),
        );
        await tester.pump();
        expect(find.byType(Image), findsNothing);

        // A newer image/resolver supersedes the pending one and resolves fast.
        await tester.pumpWidget(
          wrap(
            AcpInlineImage(
              image: AcpImageContent(uri: 'file:///b.png'),
              resolver: (image) async => _pngBytes,
            ),
          ),
        );
        await settleImage(tester);
        expect(find.byType(Image), findsOneWidget);

        // The stale completion arrives last and must be ignored.
        slow.complete(null);
        await settleImage(tester);
        expect(find.byType(Image), findsOneWidget);
        expect(find.text('Image failed to load'), findsNothing);
      });

      Uint8List displayedImageBytes(WidgetTester tester) {
        final image = tester.widget<Image>(find.byType(Image));
        return ((image.image as ResizeImage).imageProvider as MemoryImage)
            .bytes;
      }

      // The engine reads image headers and pixels in real time, so frames alone
      // do not get there. Only a result that never comes takes 20 seconds.
      Future<void> pumpUntil(WidgetTester tester, bool Function() done) async {
        final waited = Stopwatch()..start();
        while (!done() && waited.elapsed < const Duration(seconds: 20)) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump();
        }
      }

      Future<void> pumpInlineImage(
        WidgetTester tester,
        AcpImageContent image, {
        AcpImageResolver? resolver,
      }) async {
        await tester.pumpWidget(
          wrap(AcpInlineImage(image: image, resolver: resolver)),
        );
        await pumpUntil(
          tester,
          () => find.byType(CircularProgressIndicator).evaluate().isEmpty,
        );
        await tester.pumpAndSettle();
      }

      testWidgets('reuses data-image decode across remounts', (tester) async {
        final dataUri = 'data:image/png;base64,${base64Encode(_pngBytes)}';
        final image = AcpImageContent(uri: dataUri, label: 'diagram');

        await pumpInlineImage(tester, image);
        expect(acpInlineDataImageDecodeCount, 1);
        expect(acpInlineImageCacheEntryCount, 1);

        await tester.pumpWidget(wrap(const SizedBox.shrink()));
        await tester.pump();
        await tester.pumpWidget(wrap(AcpInlineImage(image: image)));
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(find.byType(Image), findsOneWidget);
        await tester.pumpAndSettle();

        expect(acpInlineDataImageDecodeCount, 1);
        expect(acpInlineImageCacheEntryCount, 1);
      });

      for (final changeResolver in [false, true]) {
        testWidgets(
          'resolves file images again on remount, new resolver: $changeResolver',
          (tester) async {
            var firstCalls = 0;
            var secondCalls = 0;
            final firstBytes = Uint8List.fromList(_pngBytes);
            final secondBytes = Uint8List.fromList([..._pngBytes, 0]);
            var currentBytes = firstBytes;
            final image = AcpImageContent(uri: 'file:///tmp/result.png');
            Future<Uint8List?> firstResolver(AcpImageContent _) async {
              firstCalls++;
              return currentBytes;
            }

            Future<Uint8List?> secondResolver(AcpImageContent _) async {
              secondCalls++;
              return secondBytes;
            }

            for (var frame = 0; frame < 2; frame++) {
              await pumpInlineImage(tester, image, resolver: firstResolver);
              expect(displayedImageBytes(tester), firstBytes);
              expect(firstCalls, 1);
              expect(acpInlineImageCacheEntryCount, 0);
            }
            await tester.pumpWidget(wrap(const SizedBox.shrink()));
            currentBytes = secondBytes;
            await pumpInlineImage(
              tester,
              image,
              resolver: changeResolver ? secondResolver : firstResolver,
            );

            expect(firstCalls, changeResolver ? 1 : 2);
            expect(secondCalls, changeResolver ? 1 : 0);
            expect(displayedImageBytes(tester), secondBytes);
            expect(acpInlineImageCacheEntryCount, 0);
          },
        );
      }

      for (final (failure, data) in [
        ('invalid base64', 'not-base64!!!'),
        ('invalid image header', base64Encode([1, 2, 3])),
        ('invalid bitmap', base64Encode(buildPng(40, 20))),
      ]) {
        testWidgets('$failure falls back to the original file once', (
          tester,
        ) async {
          final image = AcpImageContent(
            dataUri: 'data:image/png;base64,$data',
            uri: 'file:///tmp/fallback.png',
          );
          var calls = 0;
          Future<Uint8List?> resolve(AcpImageContent fallback) async {
            calls++;
            expect(fallback.uri, image.uri);
            expect(fallback.sourceKind, AcpImageSourceKind.fileUri);
            return _pngBytes;
          }

          await tester.pumpWidget(
            wrap(AcpInlineImage(image: image, resolver: resolve)),
          );
          await pumpUntil(
            tester,
            // The broken image stays for one more frame after the call.
            () =>
                find.byType(Image).evaluate().isNotEmpty &&
                identical(displayedImageBytes(tester), _pngBytes),
          );
          await tester.pumpAndSettle();
          expect(displayedImageBytes(tester), _pngBytes);
          expect(calls, 1);
          expect(acpInlineImageCacheEntryCount, 0);
        });
      }

      testWidgets(
        'encoded image cache follows data even when the original URI is unchanged',
        (tester) async {
          for (final payload in [
            _pngBytes,
            Uint8List.fromList([..._pngBytes, 0]),
          ]) {
            await pumpInlineImage(
              tester,
              AcpImageContent(
                dataUri: 'data:image/png;base64,${base64Encode(payload)}',
                uri: 'file:///tmp/result.png',
              ),
            );
            expect(displayedImageBytes(tester), payload);
          }
          expect(acpInlineDataImageDecodeCount, 2);
          expect(acpInlineImageCacheEntryCount, 2);
        },
      );

      testWidgets('decodes a max-size data image through the worker', (
        tester,
      ) async {
        const size = kAcpAttachmentImageDisplayMaxBytes;
        final bytes = Uint8List(size)..setRange(0, _pngBytes.length, _pngBytes);
        final image = AcpImageContent(
          dataUri: 'data:image/png;base64,${base64Encode(bytes)}',
          uri: 'attachment://local/large.png',
        );
        var resolveCalls = 0;
        await tester.runAsync(() async {
          await tester.pumpWidget(
            wrap(
              AcpInlineImage(
                image: image,
                resolver: (_) async {
                  resolveCalls++;
                  return null;
                },
              ),
            ),
          );
          for (
            var attempt = 0;
            attempt < 200 && find.byType(Image).evaluate().isEmpty;
            attempt++
          ) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
            await tester.pump();
          }
        });
        expect(find.text('Image too large to display'), findsNothing);
        expect(displayedImageBytes(tester).length, size);
        expect(acpInlineDataImageDecodeCount, 1);
        expect(resolveCalls, 0);
      });
    });

    group('AcpAuthMethodSheet', () {
      testWidgets('cancelling an agent sign-in cancels its request', (
        tester,
      ) async {
        final pending = Completer<AcpSessionError?>();
        AcpRequestCancellation? captured;
        final request = AcpAuthenticationRequest(
          hostId: 1,
          providerId: 'copilot',
          providerLabel: 'Copilot CLI',
          methods: const [
            AcpAuthMethod(id: 'agent-login', name: 'Agent login'),
          ],
          authenticate: (_, {cancellation, onBrowserLaunch}) {
            captured = cancellation;
            return pending.future;
          },
        );
        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              theme: FluttyTheme.dark,
              home: Builder(
                builder: (context) => Scaffold(
                  body: TextButton(
                    onPressed: () => showModalBottomSheet<void>(
                      context: context,
                      isScrollControlled: true,
                      builder: (_) => AcpAuthMethodSheet(request: request),
                    ),
                    child: const Text('open'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('open'));
        await tester.pumpAndSettle();

        await tester.tap(find.text('Agent login'));
        await tester.pump();
        expect(captured, isNotNull);
        expect(captured!.isCancelled, isFalse);

        await tester.tap(find.text('Cancel sign-in'));
        await tester.pumpAndSettle();
        expect(captured!.isCancelled, isTrue);
        expect(find.byType(AcpAuthMethodSheet), findsNothing);

        pending.complete(null);
        await tester.pumpAndSettle();
        expect(find.byType(AcpAuthMethodSheet), findsNothing);
      });

      testWidgets(
        'shows device browser controls and code when redirected URL arrives',
        (tester) async {
          final pending = Completer<AcpSessionError?>();
          void Function(AcpAuthBrowserLaunch)? emitBrowser;
          var reopenCount = 0;
          final request = AcpAuthenticationRequest(
            hostId: 1,
            providerId: 'builtin:grok-build',
            providerLabel: 'Grok',
            methods: const [AcpAuthMethod(id: 'grok.com', name: 'Grok')],
            authenticate: (_, {cancellation, onBrowserLaunch}) {
              emitBrowser = onBrowserLaunch;
              return pending.future;
            },
          );
          await tester.pumpWidget(
            ProviderScope(
              child: MaterialApp(
                theme: FluttyTheme.dark,
                home: Scaffold(
                  body: AcpAuthMethodSheet(
                    request: request,
                    offerProviderCommand: true,
                  ),
                ),
              ),
            ),
          );
          expect(find.text('Sign in in terminal'), findsOneWidget);
          expect(
            find.text('Signs in through the agent (opens browser here)'),
            findsOneWidget,
          );

          await tester.tap(find.text('Grok'));
          await tester.pump();
          expect(emitBrowser, isNotNull);

          emitBrowser!(
            AcpAuthBrowserLaunch(
              uri: Uri.parse(
                'https://accounts.x.ai/oauth2/device?user_code=ABCD-1234',
              ),
              launched: true,
              hasLoopbackTarget: true,
              loopbackForwarded: true,
              loopbackBindFailed: false,
              usedInAppBrowser: true,
              userCode: 'ABCD-1234',
              reopen: () async {
                reopenCount++;
                return true;
              },
            ),
          );
          await tester.pump();

          expect(find.text('ABCD-1234'), findsOneWidget);
          expect(find.text('Open sign-in page'), findsOneWidget);
          expect(find.text('Copy link'), findsOneWidget);
          expect(
            find.textContaining('Local sign-in callback is forwarded over SSH'),
            findsOneWidget,
          );

          await tester.tap(find.text('Open sign-in page'));
          await tester.pump();
          expect(reopenCount, 1);

          pending.complete(null);
          await tester.pumpAndSettle();
        },
      );

      testWidgets(
        'warns when callback port binding fails and clears warning after retry succeeds',
        (tester) async {
          final pending = Completer<AcpSessionError?>();
          void Function(AcpAuthBrowserLaunch)? emitBrowser;
          var reopenCount = 0;
          final request = AcpAuthenticationRequest(
            hostId: 1,
            providerId: 'builtin:grok-build',
            providerLabel: 'Grok',
            methods: const [AcpAuthMethod(id: 'grok.com', name: 'Grok')],
            authenticate: (_, {cancellation, onBrowserLaunch}) {
              emitBrowser = onBrowserLaunch;
              return pending.future;
            },
          );
          await tester.pumpWidget(
            ProviderScope(
              child: MaterialApp(
                theme: FluttyTheme.dark,
                home: Scaffold(body: AcpAuthMethodSheet(request: request)),
              ),
            ),
          );

          await tester.tap(find.text('Grok'));
          await tester.pump();
          expect(emitBrowser, isNotNull);

          final uri = Uri.parse(
            'https://accounts.x.ai/oauth2/authorize'
            '?redirect_uri=http%3A%2F%2F127.0.0.1%3A8765%2Fcb',
          );
          emitBrowser!(
            AcpAuthBrowserLaunch(
              uri: uri,
              launched: true,
              hasLoopbackTarget: true,
              loopbackForwarded: false,
              loopbackBindFailed: true,
              usedInAppBrowser: false,
              reopen: () async {
                reopenCount++;
                emitBrowser!(
                  AcpAuthBrowserLaunch(
                    uri: uri,
                    launched: true,
                    hasLoopbackTarget: true,
                    loopbackForwarded: true,
                    loopbackBindFailed: false,
                    usedInAppBrowser: true,
                    reopen: () async => true,
                  ),
                );
                return true;
              },
            ),
          );
          await tester.pump();

          expect(
            find.textContaining(
              'Could not forward the local sign-in callback port over SSH',
            ),
            findsOneWidget,
          );
          expect(
            find.textContaining(
              'Unless you are connected to this same machine',
            ),
            findsOneWidget,
          );
          expect(
            find.textContaining('Local sign-in callback is forwarded over SSH'),
            findsNothing,
          );

          await tester.tap(find.text('Open sign-in page'));
          await tester.pump();
          expect(reopenCount, 1);
          expect(
            find.textContaining(
              'Could not forward the local sign-in callback port over SSH',
            ),
            findsNothing,
          );
          expect(
            find.textContaining('Local sign-in callback is forwarded over SSH'),
            findsOneWidget,
          );

          pending.complete(null);
          await tester.pumpAndSettle();
        },
      );
    });

    group('AcpResourceChip', () {
      testWidgets('draws the icon the agent sent, or its own when that is '
          'broken', (tester) async {
        Widget chip(String data) => wrap(
          AcpResourceChip(
            resource: AcpResourceRef(
              uri: 'https://example.com/issue/1',
              name: 'Issue 1',
              icons: [
                (
                  image: AcpImageContent(uri: 'data:image/png;base64,$data'),
                  dark: null,
                ),
              ],
            ),
          ),
        );
        Future<void> settle() async {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 100)),
          );
          await tester.pump();
        }

        await tester.pumpWidget(chip('bm90IGFuIGltYWdl'));
        await settle();
        expect(find.byIcon(Icons.link_rounded), findsOneWidget);
        expect(find.byType(Image), findsNothing);

        await tester.pumpWidget(
          chip(
            'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9Q'
            'DwADhgGAWjR9awAAAABJRU5ErkJggg==',
          ),
        );
        await settle();
        expect(find.byType(Image), findsOneWidget);
        expect(find.byIcon(Icons.link_rounded), findsNothing);
        expect(tester.takeException(), isNull);
      });

      testWidgets('shows name, metadata and fires open/copy callbacks', (
        tester,
      ) async {
        final clipboardCalls = <MethodCall>[];
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async {
            if (call.method == 'Clipboard.setData') {
              clipboardCalls.add(call);
            }
            return null;
          },
        );

        AcpResourceRef? opened;
        AcpResourceRef? copied;
        await tester.pumpWidget(
          wrap(
            AcpResourceChip(
              resource: const AcpResourceRef(
                uri: 'file:///a/report.pdf',
                mimeType: 'application/pdf',
                sizeBytes: 2048,
              ),
              onOpen: (r) => opened = r,
              onCopy: (r) => copied = r,
            ),
          ),
        );
        await tester.pump();
        expect(find.text('report.pdf'), findsOneWidget);
        expect(find.text('application/pdf · 2 KB'), findsOneWidget);

        await tester.tap(find.text('report.pdf'));
        expect(opened?.uri, 'file:///a/report.pdf');

        await tester.tap(find.byIcon(Icons.copy_rounded));
        await tester.pump();
        expect(copied?.uri, 'file:///a/report.pdf');
        expect(
          (clipboardCalls.single.arguments as Map)['text'],
          'file:///a/report.pdf',
        );

        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        );
      });
    });

    group('AcpDiffView paging', () {
      String bigDiff(int lines) => List.generate(
        lines,
        (i) => 'ctx-${i.toString().padLeft(4, '0')}',
      ).join('\n');

      testWidgets('bounds huge diffs and pages with show more/less', (
        tester,
      ) async {
        await tester.pumpWidget(
          wrap(
            AcpDiffView(
              diff: AcpDiff(path: 'big.txt', unifiedDiff: bigDiff(5000)),
            ),
          ),
        );
        await tester.pump();

        // Only the first page of lines is built.
        expect(find.text('ctx-0000'), findsOneWidget);
        expect(find.text('ctx-0199'), findsOneWidget);
        expect(find.text('ctx-0200'), findsNothing);
        expect(find.text('Showing 200 of 5000 lines'), findsOneWidget);
        expect(find.textContaining('Show more lines'), findsOneWidget);
        expect(find.text('Show less'), findsNothing);

        // Reveal another page.
        await tester.ensureVisible(find.textContaining('Show more lines'));
        await tester.pump();
        await tester.tap(find.textContaining('Show more lines'));
        await tester.pump();
        expect(find.text('ctx-0200'), findsOneWidget);
        expect(find.text('ctx-0399'), findsOneWidget);
        expect(find.text('ctx-0400'), findsNothing);
        expect(find.text('Show less'), findsOneWidget);

        // Collapse back to the initial cap.
        await tester.ensureVisible(find.text('Show less'));
        await tester.pump();
        await tester.tap(find.text('Show less'));
        await tester.pump();
        expect(find.text('ctx-0200'), findsNothing);
        expect(find.text('Showing 200 of 5000 lines'), findsOneWidget);
      });

      testWidgets('small diffs show no paging control', (tester) async {
        await tester.pumpWidget(
          wrap(
            AcpDiffView(
              diff: AcpDiff(path: 'small.txt', unifiedDiff: bigDiff(10)),
            ),
          ),
        );
        await tester.pump();
        expect(find.textContaining('Show more lines'), findsNothing);
        expect(find.textContaining('Showing'), findsNothing);
        expect(find.text('ctx-0009'), findsOneWidget);
      });

      testWidgets('respects a custom initial line cap', (tester) async {
        await tester.pumpWidget(
          wrap(
            AcpDiffView(
              diff: AcpDiff(path: 'mid.txt', unifiedDiff: bigDiff(20)),
              initialLineCap: 5,
            ),
          ),
        );
        await tester.pump();
        expect(find.text('ctx-0004'), findsOneWidget);
        expect(find.text('ctx-0005'), findsNothing);
        expect(find.text('Showing 5 of 20 lines'), findsOneWidget);
      });

      testWidgets('truncates a huge single-line source before splitting', (
        tester,
      ) async {
        // A single enormous line with no newlines must not be split wholesale.
        final huge = 'x' * 5000;
        await tester.pumpWidget(
          wrap(
            AcpDiffView(
              diff: AcpDiff(path: 'oneline.txt', unifiedDiff: huge),
              maxSourceChars: 100,
            ),
          ),
        );
        await tester.pump();
        expect(find.text('Diff truncated (very large)'), findsOneWidget);
        // Only the bounded 100-char prefix is rendered as a single line.
        final rendered = tester.widget<Text>(
          find.textContaining(RegExp(r'^x+$')),
        );
        expect(rendered.data, hasLength(100));
      });

      testWidgets('truncates huge multi-line source and shows a notice', (
        tester,
      ) async {
        final huge = List.generate(2000, (i) => 'ctx-$i').join('\n');
        await tester.pumpWidget(
          wrap(
            AcpDiffView(
              diff: AcpDiff(path: 'many.txt', unifiedDiff: huge),
              maxSourceChars: 50,
              initialLineCap: 5,
            ),
          ),
        );
        await tester.pump();
        expect(find.text('Diff truncated (very large)'), findsOneWidget);
        // The line list is derived only from the bounded 50-char prefix, so far
        // fewer than 2000 lines exist.
        expect(find.text('ctx-1999'), findsNothing);
      });

      testWidgets('exposes truncation in semantics', (tester) async {
        final handle = tester.ensureSemantics();
        await tester.pumpWidget(
          wrap(
            AcpDiffView(
              diff: AcpDiff(path: 'big.txt', unifiedDiff: 'x' * 5000),
              maxSourceChars: 100,
            ),
          ),
        );
        await tester.pump();
        expect(
          find.bySemanticsLabel(
            RegExp('Diff truncated because it exceeds 100 characters'),
          ),
          findsOneWidget,
        );
        handle.dispose();
      });
    });
  });
  registerAcpAttachmentStripTests();
  registerAcpConcurrencyChoiceTests();
  registerAcpConfigOptionControlsTests();
  registerAcpNativeStartingViewTests();
  registerAcpPermissionSurfaceTests();
  registerAcpSlashCommandPickerTests();
  registerAcpTranscriptToolsTests();
  registerAcpTurnRecoveryTests();
}
