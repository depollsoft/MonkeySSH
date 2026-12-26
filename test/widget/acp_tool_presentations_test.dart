// ignore_for_file: public_member_api_docs

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/domain/models/acp_terminal_display.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart';
import 'package:monkeyssh/presentation/widgets/acp_diff.dart';
import 'package:monkeyssh/presentation/widgets/acp_live_terminal_pane.dart';
import 'package:monkeyssh/presentation/widgets/acp_markdown.dart';
import 'package:monkeyssh/presentation/widgets/acp_terminal_output.dart';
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
      expect(
        find.textContaining('00:01 +12: passed', findRichText: true),
        findsOneWidget,
      );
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
      expect(
        find.textContaining('error: Undefined name foo', findRichText: true),
        findsOneWidget,
      );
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
      expect(
        find.textContaining('compiling...', findRichText: true),
        findsOneWidget,
      );

      // User manually collapses while running.
      await tester.tap(find.text('Build app'));
      await tester.pump();
      expect(
        find.textContaining('compiling...', findRichText: true),
        findsNothing,
      );

      // Status updates do not force it open again.
      await tester.pumpWidget(build(AcpToolStatus.completed));
      await tester.pump();
      expect(
        find.textContaining('compiling...', findRichText: true),
        findsNothing,
      );

      // User manually expands after completion.
      await tester.tap(find.text('Build app'));
      await tester.pump();
      expect(
        find.textContaining('compiling...', findRichText: true),
        findsOneWidget,
      );
    });

    for (final status in [AcpToolStatus.completed, AcpToolStatus.failed]) {
      testWidgets('shows the text before the diffs once when ${status.name}', (
        tester,
      ) async {
        await tester.pumpWidget(
          _wrap(
            AcpToolCallView(
              initiallyExpanded: true,
              toolCall: AcpToolCall(
                id: 'text-and-diff',
                title: 'Edit files',
                kind: AcpToolKind.edit,
                status: status,
                presentation: AcpEditToolPresentation(
                  textBeforeDiffs: 'On branch main',
                  diffs: const [
                    AcpDiff(path: 'a.txt', unifiedDiff: '@@ -1 +1 @@\n-a\n+b'),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(
          find.textContaining('On branch main', findRichText: true),
          findsOneWidget,
        );
        expect(find.byType(AcpDiffView), findsOneWidget);
      });
    }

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
      'highlights structured JSON and YAML output cleanly in standalone and grouped calls',
      (tester) async {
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
              ],
            ),
          ),
        );
        await tester.pump();

        expect(find.textContaining('"status": "ok"'), findsOneWidget);
        expect(find.textContaining('status: ok'), findsOneWidget);
        // Grouped failed call stays collapsed until tapped.
        expect(find.textContaining('boom'), findsNothing);
      },
    );

    testWidgets(
      'leads with the host-provided reason and demotes the title and command',
      (tester) async {
        final semantics = tester.ensureSemantics();
        const longReason =
            'Verify the authentication middleware rejects expired JWT tokens '
            'and preserves the refresh cookie across redirects';
        await tester.pumpWidget(
          _wrap(
            AcpToolCallView(
              toolCall: AcpToolCall(
                id: 'cmd-reason',
                title: 'Run tests',
                kind: AcpToolKind.execute,
                status: AcpToolStatus.completed,
                subject: 'flutter test test/auth_test.dart',
                reason: longReason,
                presentation: const AcpCommandToolPresentation(
                  command: 'flutter test test/auth_test.dart',
                  description: longReason,
                  stdout: '00:01 +8: All tests passed!',
                  exitCode: 0,
                ),
              ),
            ),
            width: 340,
          ),
        );
        await tester.pump();

        // Collapsed: the reason is a 1-line Inter headline, and the title and
        // command follow on a muted line below it.
        final collapsedFinder = find.text(longReason);
        expect(collapsedFinder, findsOneWidget);
        final collapsedText = tester.widget<Text>(collapsedFinder);
        expect(collapsedText.maxLines, 1);
        expect(collapsedText.overflow, TextOverflow.ellipsis);
        expect(
          collapsedText.style?.fontFamily,
          isNot(contains('JetBrains Mono')),
        );
        const detail = 'Run tests · flutter test test/auth_test.dart';
        expect(find.text(detail), findsOneWidget);
        expect(
          tester.getTopLeft(find.text(detail)).dy,
          greaterThan(tester.getBottomLeft(collapsedFinder).dy - 1),
        );
        expect(find.textContaining('All tests passed!'), findsNothing);
        expect(
          tester.getSemantics(find.byType(AcpToolCallView)).label,
          startsWith('$longReason, Run tests, flutter test'),
        );

        // Expanded: the whole reason wraps in the header, the body prints the
        // command, and neither the reason nor the command appears twice.
        await tester.tap(collapsedFinder);
        await tester.pump();
        final expandedFinder = find.text(longReason);
        expect(expandedFinder, findsOneWidget);
        final expandedText = tester.widget<Text>(expandedFinder);
        expect(expandedText.maxLines, isNull);
        expect(find.text('Run tests'), findsOneWidget);
        expect(find.text(detail), findsNothing);
        expect(find.textContaining('All tests passed!'), findsOneWidget);
        semantics.dispose();
      },
    );

    testWidgets(
      'drops the detail line of an expanded Claude shell call, whose title is the command',
      (tester) async {
        await tester.pumpWidget(
          _wrap(
            AcpToolCallView(
              toolCall: AcpToolCall(
                id: 'claude-bash',
                // What the mapper builds from Claude Code's Bash call.
                title: 'git status --short',
                kind: AcpToolKind.execute,
                status: AcpToolStatus.completed,
                name: 'Bash',
                subject: 'git status --short',
                reason: 'Show working tree status',
                presentation: const AcpCommandToolPresentation(
                  command: 'git status --short',
                  description: 'Show working tree status',
                  stdout: ' M lib/main.dart',
                  exitCode: 0,
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(find.text('Show working tree status'), findsOneWidget);
        expect(find.text('git status --short'), findsOneWidget);
        expect(
          tester.getTopLeft(find.text('git status --short')).dy,
          greaterThan(
            tester.getTopLeft(find.text('Show working tree status')).dy,
          ),
        );

        await tester.tap(find.text('Show working tree status'));
        await tester.pump();
        expect(find.text('Show working tree status'), findsOneWidget);
        expect(find.text('git status --short'), findsNothing);
        expect(find.textContaining('lib/main.dart'), findsOneWidget);
      },
    );

    testWidgets(
      'keeps the command in the header when a client terminal shows the output',
      (tester) async {
        // After a reconnect the terminal is gone, so the body only says so
        // and the header is the one place that names the command.
        final gone = ValueNotifier<AcpTerminalDisplay?>(null);
        addTearDown(gone.dispose);
        await tester.pumpWidget(
          _wrap(
            AcpTerminalOutputScope(
              resolver: (_) => gone,
              child: AcpToolCallView(
                toolCall: AcpToolCall(
                  id: 'client-term',
                  title: 'npm run build',
                  kind: AcpToolKind.execute,
                  status: AcpToolStatus.completed,
                  subject: 'npm run build',
                  reason: 'Build the web bundle',
                  terminalIds: const ['term-1'],
                  presentation: const AcpCommandToolPresentation(
                    command: 'npm run build',
                    terminalId: 'term-1',
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Build the web bundle'));
        await tester.pump();

        expect(
          find.text('Terminal output is no longer available'),
          findsOneWidget,
        );
        expect(find.text('npm run build'), findsOneWidget);
      },
    );

    testWidgets('keeps grouped rows to one line that leads with the reason', (
      tester,
    ) async {
      const reasonWithSubject = 'Check for deprecated API usage';
      const reasonNoSubject = 'Inspect deployment status in staging';
      await tester.pumpWidget(
        _wrap(
          Column(
            children: [
              AcpToolCallView(
                key: const ValueKey('grouped-with-subject'),
                grouped: true,
                toolCall: AcpToolCall(
                  id: 'g-subj',
                  title: 'Search',
                  kind: AcpToolKind.search,
                  status: AcpToolStatus.completed,
                  subject: 'deprecated',
                  reason: reasonWithSubject,
                  presentation: AcpSearchToolPresentation(
                    pattern: 'deprecated',
                  ),
                ),
              ),
              AcpToolCallView(
                key: const ValueKey('grouped-no-subject'),
                grouped: true,
                toolCall: AcpToolCall(
                  id: 'g-nosubj',
                  title: 'Deploy check',
                  status: AcpToolStatus.completed,
                  reason: reasonNoSubject,
                ),
              ),
            ],
          ),
        ),
      );
      await tester.pump();

      // Each grouped row is one line: the reason, then the title and target.
      expect(
        find.text('$reasonWithSubject · Search · /deprecated/'),
        findsOneWidget,
      );
      expect(
        tester
            .getSize(find.byKey(const ValueKey('grouped-with-subject')))
            .height,
        closeTo(44, 0.1),
      );
      expect(find.text('$reasonNoSubject · Deploy check'), findsOneWidget);
      expect(
        tester.getSize(find.byKey(const ValueKey('grouped-no-subject'))).height,
        closeTo(44, 0.1),
      );

      // Expanding a grouped row wraps the whole reason and moves the title
      // to its own line.
      await tester.tap(find.byKey(const ValueKey('grouped-with-subject')));
      await tester.pump();
      final expandedReason = tester.widget<Text>(find.text(reasonWithSubject));
      expect(expandedReason.maxLines, isNull);
      expect(find.text('Search · /deprecated/'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('grouped-no-subject')));
      await tester.pump();
      expect(find.text('$reasonNoSubject · Deploy check'), findsNothing);
      expect(find.text(reasonNoSubject), findsOneWidget);
      expect(find.text('Deploy check'), findsOneWidget);
    });

    testWidgets(
      'keeps cards without reason unchanged and renders reason-only cards cleanly in light & dark',
      (tester) async {
        for (final theme in [FluttyTheme.dark, FluttyTheme.light]) {
          await tester.pumpWidget(
            _wrap(
              Column(
                children: [
                  AcpToolCallView(
                    key: const ValueKey('no-reason'),
                    toolCall: AcpToolCall(
                      id: 'plain',
                      title: 'Read file',
                      kind: AcpToolKind.read,
                      status: AcpToolStatus.completed,
                      subject: 'lib/main.dart',
                    ),
                  ),
                  const SizedBox(height: 8),
                  AcpToolCallView(
                    key: const ValueKey('reason-only'),
                    toolCall: AcpToolCall(
                      id: 'reason-only',
                      title: 'Ping',
                      status: AcpToolStatus.completed,
                      reason: 'Verify remote host availability before starting deployment',
                    ),
                  ),
                ],
              ),
              theme: theme,
              width: 300,
            ),
          );
          await tester.pump();

          expect(
            tester.getSize(find.byKey(const ValueKey('no-reason'))).height,
            closeTo(44, 0.1),
          );
          // Reason-only card is expandable to reveal the full wrapped reason.
          await tester.tap(find.byKey(const ValueKey('reason-only')));
          await tester.pump();
          final expandedReason = tester.widget<Text>(
            find.text(
              'Verify remote host availability before starting deployment',
            ),
          );
          expect(expandedReason.maxLines, isNull);
          expect(find.text('Ping'), findsOneWidget);
          expect(tester.takeException(), isNull);
          // Start the next theme from collapsed cards.
          await tester.pumpWidget(const SizedBox.shrink());
        }
      },
    );

    testWidgets(
      'displays signal and interrupted badges with precedence over exit code on agent commands',
      (tester) async {
        await tester.pumpWidget(
          _wrap(
            Column(
              children: [
                AcpToolCallView(
                  toolCall: AcpToolCall(
                    id: 'cmd-sigterm',
                    title: 'Run server',
                    kind: AcpToolKind.execute,
                    status: AcpToolStatus.failed,
                    presentation: const AcpCommandToolPresentation(
                      command: './server',
                      signal: 'SIGTERM',
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                AcpToolCallView(
                  toolCall: AcpToolCall(
                    id: 'cmd-interrupted',
                    title: 'Build release',
                    kind: AcpToolKind.execute,
                    status: AcpToolStatus.failed,
                    presentation: const AcpCommandToolPresentation(
                      command: 'flutter build',
                      exitCode: 0,
                      interrupted: true,
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
        await tester.pump();

        expect(find.text('signal SIGTERM'), findsOneWidget);
        expect(find.text('interrupted'), findsOneWidget);
        expect(find.text('exit 0'), findsNothing);
      },
    );

    testWidgets(
      'retains failure diagnostics for failed edit, search, and read presentations',
      (tester) async {
        await tester.pumpWidget(
          _wrap(
            Column(
              children: [
                AcpToolCallView(
                  toolCall: AcpToolCall(
                    id: 'edit-fail',
                    title: 'Edit main.dart',
                    kind: AcpToolKind.edit,
                    status: AcpToolStatus.failed,
                    rawOutput: 'old_string not found in lib/main.dart',
                    presentation: AcpEditToolPresentation(
                      filePath: 'lib/main.dart',
                      diffs: const [
                        AcpDiff(
                          path: 'lib/main.dart',
                          unifiedDiff:
                              '--- a/lib/main.dart\n+++ b/lib/main.dart\n'
                              '@@ -1 +1 @@\n-old\n+new',
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                AcpToolCallView(
                  toolCall: AcpToolCall(
                    id: 'search-fail',
                    title: 'Grep',
                    kind: AcpToolKind.search,
                    status: AcpToolStatus.failed,
                    rawOutput: 'ripgrep: regex parse error: unclosed group',
                    presentation: AcpSearchToolPresentation(pattern: '(broken'),
                  ),
                ),
                const SizedBox(height: 8),
                AcpToolCallView(
                  toolCall: AcpToolCall(
                    id: 'read-fail',
                    title: 'Read secret.key',
                    kind: AcpToolKind.read,
                    status: AcpToolStatus.failed,
                    rawOutput: 'Permission denied reading /etc/secret.key',
                    presentation: const AcpReadToolPresentation(
                      filePath: '/etc/secret.key',
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
        await tester.pump();

        expect(find.byType(AcpDiffView), findsOneWidget);
        expect(
          find.textContaining('old_string not found in lib/main.dart'),
          findsOneWidget,
        );
        expect(
          find.textContaining('ripgrep: regex parse error: unclosed group'),
          findsOneWidget,
        );
        expect(find.text('No matches found'), findsNothing);
        expect(
          find.textContaining('Permission denied reading /etc/secret.key'),
          findsOneWidget,
        );
      },
    );

    testWidgets('renders attached diffs on command presentations', (
      tester,
    ) async {
      AcpToolLocation? opened;
      await tester.pumpWidget(
        _wrap(
          AcpToolCallView(
            initiallyExpanded: true,
            onOpenLocation: (loc) => opened = loc,
            toolCall: AcpToolCall(
              id: 'cmd-diff',
              title: 'git diff',
              kind: AcpToolKind.execute,
              status: AcpToolStatus.completed,
              presentation: const AcpCommandToolPresentation(
                command: 'git diff',
                exitCode: 0,
              ),
              diffs: const [
                AcpDiff(
                  path: 'lib/app/router.dart',
                  unifiedDiff:
                      '--- a/lib/app/router.dart\n+++ b/lib/app/router.dart\n'
                      '@@ -1 +1 @@\n-oldRoute\n+newRoute',
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.byType(AcpDiffView), findsOneWidget);
      await tester.tap(find.text('lib/app/router.dart').last);
      expect(opened?.path, 'lib/app/router.dart');
    });

    testWidgets(
      'truncates long search pattern, scope path, and glob pills without overflow',
      (tester) async {
        await tester.pumpWidget(
          _wrap(
            AcpToolCallView(
              initiallyExpanded: true,
              toolCall: AcpToolCall(
                id: 'search-long-pills',
                title: 'Grep',
                kind: AcpToolKind.search,
                status: AcpToolStatus.completed,
                presentation: AcpSearchToolPresentation(
                  pattern: 'very_long_regular_expression_pattern_[a-z0-9_]+_matching_nested_symbols_across_workspace',
                  scopePath: '/workspace/packages/deeply/nested/directory/structure/presentation/widgets/tool_cards',
                  glob: '**/*_presentation_mapper_with_very_long_glob_pattern_suffix.dart',
                  matches: const [AcpSearchMatch(path: 'Dockerfile', line: 12)],
                ),
              ),
            ),
            width: 260,
          ),
        );
        await tester.pump();

        expect(tester.takeException(), isNull);
        expect(find.text('Dockerfile:12'), findsOneWidget);
      },
    );

    testWidgets(
      'forwards onTapLink to detected paths in client-run terminal views',
      (tester) async {
        final tappedHrefs = <String?>[];
        final display = ValueNotifier<AcpTerminalDisplay?>(
          const AcpTerminalDisplay(
            terminalId: 'term-1',
            command: 'dart analyze',
            output: 'error at lib/presentation/widgets/acp_tool_call.dart:42',
            exited: true,
            exitCode: 1,
          ),
        );
        addTearDown(display.dispose);

        for (final withPresentation in [true, false]) {
          tappedHrefs.clear();
          await tester.pumpWidget(
            _wrap(
              AcpTerminalOutputScope(
                resolver: (_) => display,
                child: AcpToolCallView(
                  key: ValueKey('term-path-$withPresentation'),
                  initiallyExpanded: true,
                  onTapLink: (text, href, title) => tappedHrefs.add(href),
                  toolCall: AcpToolCall(
                    id: 'term-call-$withPresentation',
                    title: 'Analyze',
                    kind: AcpToolKind.execute,
                    status: AcpToolStatus.failed,
                    terminalIds: const ['term-1'],
                    presentation: withPresentation
                        ? const AcpCommandToolPresentation(
                            command: 'dart analyze',
                            terminalId: 'term-1',
                          )
                        : null,
                  ),
                ),
              ),
            ),
          );
          await tester.pump();

          final pane = tester.widget<AcpLiveTerminalPane>(
            find.byType(AcpLiveTerminalPane),
          );
          expect(pane.onTapPath, isNotNull);
          pane.onTapPath!('lib/presentation/widgets/acp_tool_call.dart:42');
          expect(tappedHrefs, hasLength(1));
          expect(
            Uri.parse(tappedHrefs.single!).queryParameters['path'],
            'lib/presentation/widgets/acp_tool_call.dart:42',
          );
        }
      },
    );
  });
}
