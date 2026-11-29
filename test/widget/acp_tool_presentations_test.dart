// ignore_for_file: public_member_api_docs

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart';
import 'package:monkeyssh/presentation/widgets/acp_diff.dart';
import 'package:monkeyssh/presentation/widgets/acp_live_terminal_pane.dart';
import 'package:monkeyssh/presentation/widgets/acp_markdown.dart';
import 'package:monkeyssh/presentation/widgets/acp_tool_call.dart';
import 'package:monkeyssh/presentation/widgets/cursor_block.dart';

Widget _wrap(Widget child, {ThemeData? theme, double width = 382}) =>
    MaterialApp(
      theme: theme ?? FluttyTheme.dark,
      home: MediaQuery(
        data: const MediaQueryData(disableAnimations: true),
        child: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: width,
              child: SingleChildScrollView(child: child),
            ),
          ),
        ),
      ),
    );

void main() {
  group('AcpToolCallView rich presentations', () {
    setUp(() => FluttyTheme.debugUseSystemFonts = true);
    tearDown(() => FluttyTheme.debugUseSystemFonts = false);

    testWidgets('renders live command presentation with ANSI output & cursor', (
      tester,
    ) async {
      final start = DateTime(2026, 1, 1, 12);
      await tester.pumpWidget(
        _wrap(
          AcpToolCallView(
            toolCall: AcpToolCall(
              id: 'cmd-1',
              title: 'Run tests',
              kind: AcpToolKind.execute,
              status: AcpToolStatus.running,
              subject: 'flutter test',
              startedAt: start,
              isStreaming: true,
              presentation: const AcpCommandToolPresentation(
                command: 'flutter test',
                cwd: '/repo/monkeyssh',
                streamedOutput: '\x1B[32m00:01 +12:\x1B[0m passed\n',
                isLiveOutput: true,
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.byType(AcpLiveTerminalPane), findsOneWidget);
      expect(find.textContaining('00:01 +12: passed'), findsOneWidget);
      expect(find.text('/repo/monkeyssh'), findsOneWidget);
      expect(find.byType(CursorBlock), findsOneWidget);
    });

    testWidgets('stays expanded on failure and shows stderr + exit code', (
      tester,
    ) async {
      Widget build(AcpToolStatus status) => _wrap(
        AcpToolCallView(
          toolCall: AcpToolCall(
            id: 'cmd-fail',
            title: 'Run dart analyze',
            kind: AcpToolKind.execute,
            status: status,
            subject: 'dart analyze',
            presentation: AcpCommandToolPresentation(
              command: 'dart analyze',
              stdout: 'Analyzing...',
              stderr: 'error: Undefined name foo',
              exitCode: status == AcpToolStatus.failed ? 1 : null,
            ),
          ),
        ),
      );

      await tester.pumpWidget(build(AcpToolStatus.running));
      await tester.pump();
      await tester.pumpWidget(build(AcpToolStatus.failed));
      await tester.pump();

      expect(find.text('failed'), findsOneWidget);
      expect(find.text('exit 1'), findsAtLeastNWidgets(1));
      expect(find.textContaining('error: Undefined name foo'), findsOneWidget);
    });

    testWidgets('honors user manual toggle across status updates', (
      tester,
    ) async {
      Widget build(AcpToolStatus status) => _wrap(
        AcpToolCallView(
          toolCall: AcpToolCall(
            id: 'manual-1',
            title: 'Build app',
            kind: AcpToolKind.execute,
            status: status,
            presentation: const AcpCommandToolPresentation(
              command: 'flutter build',
              stdout: 'compiling...',
            ),
          ),
        ),
      );

      await tester.pumpWidget(build(AcpToolStatus.running));
      await tester.pump();
      expect(find.textContaining('compiling...'), findsOneWidget);

      // User manually collapses while running.
      await tester.tap(find.text('Build app'));
      await tester.pump();
      expect(find.textContaining('compiling...'), findsNothing);

      // Status updates do not force it open again.
      await tester.pumpWidget(build(AcpToolStatus.completed));
      await tester.pump();
      expect(find.textContaining('compiling...'), findsNothing);

      // User manually expands after completion.
      await tester.tap(find.text('Build app'));
      await tester.pump();
      expect(find.textContaining('compiling...'), findsOneWidget);
    });

    testWidgets('renders edit presentation with diff stats and tappable path', (
      tester,
    ) async {
      AcpToolLocation? opened;
      await tester.pumpWidget(
        _wrap(
          AcpToolCallView(
            initiallyExpanded: true,
            onOpenLocation: (loc) => opened = loc,
            toolCall: AcpToolCall(
              id: 'edit-1',
              title: 'Edit theme.dart',
              kind: AcpToolKind.edit,
              status: AcpToolStatus.completed,
              subject: 'lib/app/theme.dart',
              presentation: AcpEditToolPresentation(
                filePath: 'lib/app/theme.dart',
                addedLines: 2,
                removedLines: 1,
                diffs: const [
                  AcpDiff(
                    path: 'lib/app/theme.dart',
                    unifiedDiff:
                        '--- a/lib/app/theme.dart\n+++ b/lib/app/theme.dart\n'
                        '@@ -1,2 +1,3 @@\n-old\n+new1\n+new2',
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.byType(AcpDiffView), findsOneWidget);
      expect(find.text('+2'), findsAtLeastNWidgets(1));
      expect(find.text('-1'), findsAtLeastNWidgets(1));
      await tester.tap(find.text('lib/app/theme.dart').last);
      expect(opened?.path, 'lib/app/theme.dart');
    });

    testWidgets('renders read presentation with range, language & code', (
      tester,
    ) async {
      AcpToolLocation? opened;
      await tester.pumpWidget(
        _wrap(
          AcpToolCallView(
            initiallyExpanded: true,
            onOpenLocation: (loc) => opened = loc,
            toolCall: AcpToolCall(
              id: 'read-1',
              title: 'Read main.dart',
              kind: AcpToolKind.read,
              status: AcpToolStatus.completed,
              subject: 'lib/main.dart',
              presentation: const AcpReadToolPresentation(
                filePath: 'lib/main.dart',
                startLine: 10,
                endLine: 20,
                language: 'dart',
                content: 'void main() {\n  print("hi");\n}',
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('L10–20'), findsAtLeastNWidgets(1));
      expect(find.text('dart'), findsOneWidget);
      expect(find.textContaining('void main()'), findsOneWidget);
      await tester.tap(find.text('lib/main.dart').last);
      expect(opened?.path, 'lib/main.dart');
      expect(opened?.line, 10);
    });

    testWidgets('renders search presentation with tappable match rows', (
      tester,
    ) async {
      AcpToolLocation? opened;
      await tester.pumpWidget(
        _wrap(
          AcpToolCallView(
            initiallyExpanded: true,
            onOpenLocation: (loc) => opened = loc,
            toolCall: AcpToolCall(
              id: 'search-1',
              title: 'Search CursorBlock',
              kind: AcpToolKind.search,
              status: AcpToolStatus.completed,
              subject: 'CursorBlock',
              presentation: AcpSearchToolPresentation(
                pattern: 'CursorBlock',
                scopePath: 'lib/presentation',
                totalMatchCount: 2,
                matches: const [
                  AcpSearchMatch(
                    path: 'lib/presentation/widgets/cursor_block.dart',
                    line: 15,
                    preview: 'class CursorBlock extends StatefulWidget {',
                  ),
                  AcpSearchMatch(
                    path: 'lib/presentation/widgets/acp_tool_call.dart',
                    line: 420,
                    preview: 'leading = CursorBlock(color: scheme.primary);',
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('2 matches'), findsAtLeastNWidgets(1));
      expect(
        find.text('lib/presentation/widgets/cursor_block.dart:15'),
        findsOneWidget,
      );
      await tester.tap(
        find.text('lib/presentation/widgets/cursor_block.dart:15'),
      );
      expect(opened?.path, 'lib/presentation/widgets/cursor_block.dart');
      expect(opened?.line, 15);
    });

    testWidgets('renders batch presentation as structured checklist', (
      tester,
    ) async {
      await tester.pumpWidget(
        _wrap(
          AcpToolCallView(
            toolCall: AcpToolCall(
              id: 'batch-1',
              title: 'Inspect workspace',
              status: AcpToolStatus.running,
              presentation: AcpBatchToolPresentation(
                items: const [
                  AcpBatchToolItem(
                    tool: 'grep',
                    status: AcpToolStatus.completed,
                    subject: 'terminal_output',
                    detail: '4 matches',
                  ),
                  AcpBatchToolItem(
                    tool: 'read_file',
                    status: AcpToolStatus.running,
                    subject: 'lib/domain/models/acp_timeline.dart',
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('1/2'), findsOneWidget);
      expect(find.text('1/2 complete'), findsOneWidget);
      expect(find.text('grep'), findsOneWidget);
      expect(find.text('4 matches'), findsOneWidget);
      expect(find.text('read_file'), findsOneWidget);
      // Must NOT render as raw YAML list.
      expect(find.textContaining('- tool:'), findsNothing);
    });

    testWidgets('renders fetch and structured presentations in light & dark', (
      tester,
    ) async {
      for (final theme in [FluttyTheme.dark, FluttyTheme.light]) {
        await tester.pumpWidget(
          _wrap(
            Column(
              children: [
                AcpToolCallView(
                  initiallyExpanded: true,
                  toolCall: AcpToolCall(
                    id: 'fetch-1',
                    title: 'Fetch docs',
                    kind: AcpToolKind.fetch,
                    status: AcpToolStatus.completed,
                    subject: 'https://docs.example.dev/acp',
                    presentation: const AcpFetchToolPresentation(
                      url: 'https://docs.example.dev/acp',
                      host: 'docs.example.dev',
                      content: '**ACP Spec**\n\nSupports live tool output.',
                      isMarkdown: true,
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                AcpToolCallView(
                  initiallyExpanded: true,
                  toolCall: AcpToolCall(
                    id: 'mcp-1',
                    title: 'Query issues',
                    status: AcpToolStatus.completed,
                    presentation: AcpStructuredToolPresentation(
                      inputs: const [
                        AcpToolField(key: 'repo', value: 'monkeyssh'),
                        AcpToolField(key: 'state', value: 'open'),
                      ],
                      outputFields: const [
                        AcpToolField(key: 'count', value: '3'),
                      ],
                    ),
                  ),
                ),
              ],
            ),
            theme: theme,
          ),
        );
        await tester.pump();

        expect(find.byType(AcpMarkdown), findsOneWidget);
        expect(find.text('ACP Spec'), findsOneWidget);
        expect(find.text('repo'), findsOneWidget);
        expect(find.text('monkeyssh'), findsOneWidget);
        expect(find.text('count'), findsOneWidget);
        expect(find.text('3'), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
    });

    testWidgets(
      'highlights structured JSON and YAML output cleanly and respects grouped/subagent modes',
      (tester) async {
        var subagentToggled = false;
        await tester.pumpWidget(
          _wrap(
            Column(
              children: [
                AcpToolCallView(
                  initiallyExpanded: true,
                  toolCall: AcpToolCall(
                    id: 'json-out',
                    title: 'Fetch config',
                    status: AcpToolStatus.completed,
                    presentation: AcpStructuredToolPresentation(
                      outputText: '{"status": "ok", "count": 2}',
                      outputIsJson: true,
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                AcpToolCallView(
                  initiallyExpanded: true,
                  toolCall: AcpToolCall(
                    id: 'yaml-out',
                    title: 'Inspect YAML',
                    status: AcpToolStatus.completed,
                    presentation: AcpStructuredToolPresentation(
                      outputText: 'status: ok\ncount: 2',
                      outputIsJson: true,
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                AcpToolCallView(
                  grouped: true,
                  autoExpandWhenActive: false,
                  toolCall: AcpToolCall(
                    id: 'grouped-fail',
                    title: 'Grouped failure',
                    kind: AcpToolKind.execute,
                    status: AcpToolStatus.failed,
                    presentation: const AcpCommandToolPresentation(
                      command: 'dart test',
                      stderr: 'boom',
                      exitCode: 1,
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                AcpToolCallView(
                  subagentExpanded: false,
                  onToggleSubagent: () => subagentToggled = true,
                  toolCall: AcpToolCall(
                    id: 'sub-1',
                    title: 'Explore repo',
                    status: AcpToolStatus.completed,
                    subject: 'lib/',
                    presentation: AcpStructuredToolPresentation(
                      outputText: 'hidden while collapsed',
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
        await tester.pump();

        expect(find.textContaining('"status": "ok"'), findsOneWidget);
        expect(find.textContaining('status: ok'), findsOneWidget);
        // Grouped failed call stays collapsed until tapped.
        expect(find.textContaining('boom'), findsNothing);
        // Subagent collapsed hides subject preview and details, appends label.
        expect(find.text('Explore repo (subagent)'), findsOneWidget);
        expect(find.textContaining('hidden while collapsed'), findsNothing);

        await tester.tap(find.text('Explore repo (subagent)'));
        await tester.pump();
        expect(subagentToggled, isTrue);
      },
    );
  });
}
