// ignore_for_file: public_member_api_docs

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/app/theme.dart';
import 'package:monkeyssh/domain/models/acp_protocol.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart' as d;
import 'package:monkeyssh/domain/models/acp_timeline.dart' as d;
import 'package:monkeyssh/domain/models/acp_updates.dart' as d;
import 'package:monkeyssh/presentation/models/acp_timeline.dart';
import 'package:monkeyssh/presentation/models/acp_timeline_mapper.dart';
import 'package:monkeyssh/presentation/models/acp_transcript_markdown.dart';
import 'package:monkeyssh/presentation/widgets/acp_config_option_controls.dart';
import 'package:monkeyssh/presentation/widgets/acp_diff.dart';
import 'package:monkeyssh/presentation/widgets/acp_plan.dart';
import 'package:monkeyssh/presentation/widgets/acp_tool_call.dart';
import 'package:monkeyssh/presentation/widgets/acp_tool_call_summary.dart';

Widget _wrap(Widget child) => MaterialApp(
  theme: FluttyTheme.dark,
  home: MediaQuery(
    data: const MediaQueryData(disableAnimations: true),
    child: Scaffold(body: SingleChildScrollView(child: child)),
  ),
);

AcpTranscriptExport _export(List<AcpTimelineEntry> entries) =>
    buildAcpTranscriptMarkdown(
      AcpTranscriptExportSource(
        title: 'Test',
        agentLabel: 'V2 Agent',
        entries: entries,
      ),
    );

d.AcpSessionState _sessionState(d.AcpTimeline timeline) {
  final now = DateTime(2026);
  return d.AcpSessionState(
    key: AcpSessionKey.of(
      hostId: 1,
      providerId: 'v2-agent',
      bridgeId: 'bridge-1',
      acpSessionId: 'sess-1',
    ),
    providerLabel: 'V2 Agent',
    cwd: '/workspace',
    status: d.AcpConnectionStatus.ready,
    createdAt: now,
    lastActivityAt: now,
    timeline: timeline,
  );
}

void main() {
  setUp(() => FluttyTheme.debugUseSystemFonts = true);
  tearDown(() => FluttyTheme.debugUseSystemFonts = false);

  test('keeps a plan whose file link is not valid UTF-8', () {
    final builder = d.AcpTimelineBuilder(recordTimestamps: false)
      ..apply(
        d.AcpSessionUpdate.fromJson({
          'sessionUpdate': 'plan_update',
          'plan': {
            'type': 'file',
            'planId': 'plan-1',
            'uri': 'file:///tmp/caf%E9.md',
          },
        }),
      );

    final entries = mapAcpSessionTimeline(_sessionState(builder.snapshot()));
    final plan = (entries.single as AcpPlanEntry).plan;
    expect(plan.uri, 'file:///tmp/caf%E9.md');
    expect(plan.path, isNull);
  });

  group('ACP v2 diffs', () {
    testWidgets(
      'maps and renders git_patch with absolute paths without a/ b/ assumptions',
      (tester) async {
        final builder = d.AcpTimelineBuilder(recordTimestamps: false)
          ..apply(
            d.AcpSessionUpdate.fromJson({
              'sessionUpdate': 'tool_call_update',
              'toolCallId': 'call-diff-1',
              'title': 'Edit app.dart',
              'kind': 'edit',
              'status': 'completed',
              'content': [
                {
                  'type': 'diff',
                  'changes': [
                    {
                      'operation': 'modify',
                      'path': '/workspace/lib/app.dart',
                      'fileType': 'text',
                    },
                  ],
                  'patch': {
                    'format': 'git_patch',
                    'text':
                        'diff --git /workspace/lib/app.dart /workspace/lib/app.dart\n'
                        'index 1111111..2222222 100644\n'
                        '--- /workspace/lib/app.dart\n'
                        '+++ /workspace/lib/app.dart\n'
                        '@@ -1,2 +1,3 @@\n'
                        ' void main() {\n'
                        '-  print("old");\n'
                        '+  print("new");\n'
                        '+  print("extra");\n'
                        ' }',
                  },
                },
              ],
            }),
          );

        final entries = mapAcpSessionTimeline(
          _sessionState(builder.snapshot()),
        );
        final call = (entries.single as AcpToolCallEntry).toolCall;
        expect(call.diffs, hasLength(1));
        final diff = call.diffs.single;
        expect(diff.path, '/workspace/lib/app.dart');
        expect(diff.isPatchless, isFalse);
        expect(diff.patchFormat, 'git_patch');
        expect(diff.changes.single.operation, 'modify');
        expect(acpToolCallDiffStats(call), (additions: 2, deletions: 1));

        final tappedPaths = <String>[];
        await tester.pumpWidget(
          _wrap(AcpDiffView(diff: diff, onTapPath: tappedPaths.add)),
        );
        await tester.pump();

        expect(find.text('/workspace/lib/app.dart'), findsOneWidget);
        expect(find.text('modify'), findsOneWidget);
        expect(find.text('+2'), findsOneWidget);
        expect(find.text('-1'), findsOneWidget);
        expect(find.text('+  print("new");'), findsOneWidget);
        expect(find.text('-  print("old");'), findsOneWidget);

        await tester.tap(find.text('/workspace/lib/app.dart'));
        expect(tappedPaths, ['/workspace/lib/app.dart']);
      },
    );

    testWidgets('synthesizes absolute headers for bare @@ hunk-only git_patch', (
      tester,
    ) async {
      final builder = d.AcpTimelineBuilder(recordTimestamps: false)
        ..apply(
          d.AcpSessionUpdate.fromJson({
            'sessionUpdate': 'tool_call_update',
            'toolCallId': 'call-bare-hunk',
            'title': 'Add helper',
            'kind': 'edit',
            'status': 'completed',
            'content': [
              {
                'type': 'diff',
                'changes': [
                  {
                    'operation': 'add',
                    'path': '/workspace/lib/new_helper.dart',
                    'fileType': 'text',
                  },
                ],
                'patch': {
                  'format': 'git_patch',
                  'text':
                      '@@ -0,0 +1,2 @@\n+int answer() => 42;\n+final x = 1;',
                },
              },
            ],
          }),
        );

      final call =
          (mapAcpSessionTimeline(_sessionState(builder.snapshot())).single
                  as AcpToolCallEntry)
              .toolCall;
      final diff = call.diffs.single;
      expect(diff.path, '/workspace/lib/new_helper.dart');
      expect(
        diff.unifiedDiff,
        startsWith(
          '--- /dev/null\n+++ /workspace/lib/new_helper.dart\n@@ -0,0 +1,2 @@',
        ),
      );
      expect((call.presentation! as AcpEditToolPresentation).isNewFile, isTrue);

      await tester.pumpWidget(_wrap(AcpDiffView(diff: diff)));
      await tester.pump();
      expect(find.text('add'), findsOneWidget);
      expect(find.text('+2'), findsOneWidget);
      expect(find.text('+int answer() => 42;'), findsOneWidget);
    });

    testWidgets(
      'splits multi-file git_patch and preserves unmatched patchless changes',
      (tester) async {
        final builder = d.AcpTimelineBuilder(recordTimestamps: false)
          ..apply(
            d.AcpSessionUpdate.fromJson({
              'sessionUpdate': 'tool_call_update',
              'toolCallId': 'call-multi',
              'title': 'Update assets and code',
              'kind': 'edit',
              'status': 'completed',
              'content': [
                {
                  'type': 'diff',
                  'changes': [
                    {
                      'operation': 'modify',
                      'path': '/repo/a.dart',
                      'fileType': 'text',
                    },
                    {
                      'operation': 'modify',
                      'path': '/repo/b.dart',
                      'fileType': 'text',
                    },
                    {
                      'operation': 'delete',
                      'path': '/repo/logo.png',
                      'fileType': 'binary',
                      'mimeType': 'image/png',
                    },
                  ],
                  'patch': {
                    'format': 'git_patch',
                    'text':
                        'diff --git /repo/a.dart /repo/a.dart\n'
                        '--- /repo/a.dart\n'
                        '+++ /repo/a.dart\n'
                        '@@ -1 +1 @@\n'
                        '-oldA\n'
                        '+newA\n'
                        'diff --git /repo/b.dart /repo/b.dart\n'
                        '--- /repo/b.dart\n'
                        '+++ /repo/b.dart\n'
                        '@@ -1 +1 @@\n'
                        '-oldB\n'
                        '+newB',
                  },
                },
              ],
            }),
          );

        final call =
            (mapAcpSessionTimeline(_sessionState(builder.snapshot())).single
                    as AcpToolCallEntry)
                .toolCall;
        expect(call.diffs, hasLength(3));
        expect(call.diffs[0].path, '/repo/a.dart');
        expect(call.diffs[0].isPatchless, isFalse);
        expect(call.diffs[1].path, '/repo/b.dart');
        expect(call.diffs[1].isPatchless, isFalse);
        expect(call.diffs[2].path, '/repo/logo.png');
        expect(call.diffs[2].isPatchless, isTrue);
        expect(call.diffs[2].changes.single.operation, 'delete');
        expect(call.diffs[2].changes.single.fileType, 'binary');
      },
    );

    test('matches a file with spaces in its name to its change', () {
      final builder = d.AcpTimelineBuilder(recordTimestamps: false)
        ..apply(
          d.AcpSessionUpdate.fromJson({
            'sessionUpdate': 'tool_call_update',
            'toolCallId': 'call-spaces',
            'title': 'Edit files',
            'kind': 'edit',
            'status': 'completed',
            'content': [
              {
                'type': 'diff',
                'changes': [
                  {'operation': 'modify', 'path': '/repo/a.dart'},
                  {'operation': 'modify', 'path': '/repo/my file.txt'},
                ],
                'patch': {
                  'format': 'git_patch',
                  'text':
                      'diff --git a/a.dart b/a.dart\n'
                      '--- a/a.dart\n'
                      '+++ b/a.dart\n'
                      '@@ -1 +1 @@\n'
                      '-oldA\n'
                      '+newA\n'
                      'diff --git a/my file.txt b/my file.txt\n'
                      '--- a/my file.txt\t\n'
                      '+++ b/my file.txt\t\n'
                      '@@ -1 +1 @@\n'
                      '-oldB\n'
                      '+newB',
                },
              },
            ],
          }),
        );

      final call =
          (mapAcpSessionTimeline(_sessionState(builder.snapshot())).single
                  as AcpToolCallEntry)
              .toolCall;
      expect(call.diffs.map((diff) => diff.path), [
        '/repo/a.dart',
        '/repo/my file.txt',
      ]);
      expect(call.diffs.last.changes.single.operation, 'modify');
    });

    testWidgets(
      'renders patchless single move, binary delete, and multi-change summaries',
      (tester) async {
        final builder = d.AcpTimelineBuilder(recordTimestamps: false)
          ..apply(
            d.AcpSessionUpdate.fromJson({
              'sessionUpdate': 'tool_call_update',
              'toolCallId': 'call-patchless',
              'title': 'Reorganize files',
              'kind': 'move',
              'status': 'completed',
              'content': [
                {
                  'type': 'diff',
                  'changes': [
                    {
                      'operation': 'move',
                      'oldPath': '/repo/old.dart',
                      'path': '/repo/new.dart',
                      'fileType': 'text',
                    },
                  ],
                },
                {
                  'type': 'diff',
                  'changes': [
                    {
                      'operation': 'delete',
                      'path': '/repo/icon.png',
                      'fileType': 'binary',
                      'mimeType': 'image/png',
                    },
                    {
                      'operation': 'copy',
                      'oldPath': '/repo/a.bin',
                      'path': '/repo/b.bin',
                      'fileType': 'symlink',
                    },
                  ],
                },
              ],
            }),
          );

        final entries = mapAcpSessionTimeline(
          _sessionState(builder.snapshot()),
        );
        final call = (entries.single as AcpToolCallEntry).toolCall;
        expect(call.diffs, hasLength(2));
        expect(call.diffs[0].isPatchless, isTrue);
        expect(call.diffs[1].isPatchless, isTrue);
        expect(acpToolCallDiffStats(call), (additions: 0, deletions: 0));
        expect(
          (call.presentation! as AcpEditToolPresentation).isNewFile,
          isFalse,
        );

        // Verify markdown export handles patchless diffs without empty fences.
        final exported = _export(entries);
        expect(exported.markdown, contains('`move`'));
        expect(exported.markdown, contains('/repo/old.dart'));
        expect(exported.markdown, contains('/repo/new.dart'));
        expect(exported.markdown, isNot(contains('```diff\n\n```')));

        final tapped = <String>[];
        await tester.pumpWidget(
          _wrap(
            Column(
              children: [
                AcpDiffView(diff: call.diffs[0], onTapPath: tapped.add),
                AcpDiffView(diff: call.diffs[1], onTapPath: tapped.add),
              ],
            ),
          ),
        );
        await tester.pump();

        expect(find.text('move'), findsOneWidget);
        expect(find.text('/repo/old.dart → /repo/new.dart'), findsOneWidget);
        expect(find.text('2 files changed'), findsOneWidget);
        expect(find.text('delete'), findsOneWidget);
        expect(find.text('binary'), findsOneWidget);
        expect(find.text('copy'), findsOneWidget);
        expect(find.text('symlink'), findsOneWidget);
        expect(find.text('/repo/a.bin → /repo/b.bin'), findsOneWidget);

        await tester.tap(find.text('/repo/a.bin → /repo/b.bin'));
        expect(tapped, ['/repo/b.bin']);
      },
    );

    test('keeps v1 Myers diff mapping intact', () {
      final builder = d.AcpTimelineBuilder(recordTimestamps: false)
        ..apply(
          d.AcpSessionUpdate.fromJson({
            'sessionUpdate': 'tool_call',
            'toolCallId': 'call-v1',
            'title': 'Edit v1',
            'kind': 'edit',
            'status': 'completed',
            'content': [
              {
                'type': 'diff',
                'path': 'lib/v1.dart',
                'oldText': 'a\nb\n',
                'newText': 'a\nc\n',
              },
            ],
          }),
        );
      final call =
          (mapAcpSessionTimeline(_sessionState(builder.snapshot())).single
                  as AcpToolCallEntry)
              .toolCall;
      final diff = call.diffs.single;
      expect(diff.isPatchless, isFalse);
      expect(diff.changes, isEmpty);
      expect(diff.fastLineCounts, (added: 1, removed: 1));
      expect(diff.unifiedDiff, contains('--- a/lib/v1.dart'));
      expect(diff.unifiedDiff, contains('+++ b/lib/v1.dart'));
      expect(diff.unifiedDiff, contains('-b'));
      expect(diff.unifiedDiff, contains('+c'));
    });
  });

  group('ACP v2 paused status, canCancel, and display terminals', () {
    testWidgets(
      'maps paused status, canCancel, and renders paused tool call and group summary',
      (tester) async {
        final builder = d.AcpTimelineBuilder(recordTimestamps: false)
          ..apply(
            d.AcpSessionUpdate.fromJson({
              'sessionUpdate': 'tool_call_update',
              'toolCallId': 'call-paused',
              'title': 'Waiting for approval',
              'kind': 'execute',
              'status': 'paused',
              'capabilities': {'cancel': <String, Object?>{}},
            }),
          );

        final entries = mapAcpSessionTimeline(
          _sessionState(builder.snapshot()),
        );
        final entry = entries.single as AcpToolCallEntry;
        expect(entry.toolCall.status, AcpToolStatus.paused);
        expect(entry.toolCall.canCancel, isTrue);

        final summary = acpSummarizeToolCallGroup([entry]);
        expect(summary.pausedCount, 1);
        expect(summary.isPaused, isTrue);
        expect(summary.isActive, isTrue);
        expect(summary.activeCall, entry.toolCall);
        expect(summary.semanticsLabel, contains('1 paused'));

        final exported = _export(entries);
        expect(exported.markdown, contains('· paused'));

        final semantics = tester.ensureSemantics();
        await tester.pumpWidget(
          _wrap(AcpToolCallView(toolCall: entry.toolCall)),
        );
        await tester.pump();

        expect(find.text('paused'), findsOneWidget);
        expect(find.byIcon(Icons.pause_circle_outline), findsOneWidget);
        expect(
          tester.getSemantics(find.byType(AcpToolCallView)).label,
          contains('Waiting for approval, Paused'),
        );
        semantics.dispose();

        // Clearing capabilities disables canCancel.
        builder.apply(
          d.AcpSessionUpdate.fromJson({
            'sessionUpdate': 'tool_call_update',
            'toolCallId': 'call-paused',
            'capabilities': null,
          }),
        );
        final updated =
            (mapAcpSessionTimeline(_sessionState(builder.snapshot())).single
                    as AcpToolCallEntry)
                .toolCall;
        expect(updated.canCancel, isFalse);
      },
    );

    testWidgets(
      'maps timeline.terminals display terminal command, live output, exit status, and canCancel into tool call view',
      (tester) async {
        final builder = d.AcpTimelineBuilder(recordTimestamps: false)
          ..apply(
            d.AcpSessionUpdate.fromJson({
              'sessionUpdate': 'tool_call_update',
              'toolCallId': 'call-term',
              'title': 'Run tests',
              'kind': 'execute',
              'status': 'in_progress',
              'capabilities': {'cancel': <String, Object?>{}},
              'content': [
                {'type': 'terminal', 'terminalId': 'term-v2-1'},
              ],
            }),
          )
          ..apply(
            d.AcpSessionUpdate.fromJson({
              'sessionUpdate': 'terminal_update',
              'terminalId': 'term-v2-1',
              'command': 'flutter test',
              'cwd': '/workspace',
              'capabilities': {'cancel': <String, Object?>{}},
            }),
          )
          ..apply(
            d.AcpSessionUpdate.fromJson({
              'sessionUpdate': 'terminal_output_chunk',
              'terminalId': 'term-v2-1',
              'data': base64Encode(utf8.encode('Running 12 tests...\n')),
            }),
          );

        final runningCall =
            (mapAcpSessionTimeline(_sessionState(builder.snapshot())).single
                    as AcpToolCallEntry)
                .toolCall;
        // Agent-owned display terminals are not placed in client-only terminalIds.
        expect(runningCall.terminalIds, isEmpty);
        expect(runningCall.canCancel, isTrue);
        expect(runningCall.displayTerminals, hasLength(1));
        final dt = runningCall.displayTerminals.single;
        expect(dt.terminalId, 'term-v2-1');
        expect(dt.command, 'flutter test');
        expect(dt.cwd, '/workspace');
        expect(dt.output, 'Running 12 tests...\n');
        expect(dt.exited, isFalse);
        expect(dt.canCancel, isTrue);

        final cmd = runningCall.presentation! as AcpCommandToolPresentation;
        expect(cmd.command, 'flutter test');
        expect(cmd.cwd, '/workspace');
        expect(cmd.streamedOutput, 'Running 12 tests...\n');
        expect(cmd.canCancel, isTrue);
        expect(cmd.exited, isFalse);

        // Complete terminal with exit code 0 and extra output.
        builder
          ..apply(
            d.AcpSessionUpdate.fromJson({
              'sessionUpdate': 'terminal_output_chunk',
              'terminalId': 'term-v2-1',
              'data': base64Encode(utf8.encode('All tests passed!\n')),
            }),
          )
          ..apply(
            d.AcpSessionUpdate.fromJson({
              'sessionUpdate': 'terminal_update',
              'terminalId': 'term-v2-1',
              'exitStatus': {'exitCode': 0},
              'capabilities': null,
            }),
          )
          ..apply(
            d.AcpSessionUpdate.fromJson({
              'sessionUpdate': 'tool_call_update',
              'toolCallId': 'call-term',
              'status': 'completed',
            }),
          );

        final doneCall =
            (mapAcpSessionTimeline(_sessionState(builder.snapshot())).single
                    as AcpToolCallEntry)
                .toolCall;
        expect(doneCall.displayTerminals.single.exited, isTrue);
        expect(doneCall.displayTerminals.single.exitCode, 0);
        expect(doneCall.displayTerminals.single.canCancel, isFalse);

        await tester.pumpWidget(
          _wrap(AcpToolCallView(toolCall: doneCall, initiallyExpanded: true)),
        );
        await tester.pump();

        expect(find.textContaining('flutter test'), findsWidgets);
        expect(find.textContaining('All tests passed!'), findsOneWidget);
        expect(find.text('exit 0'), findsOneWidget);
      },
    );

    testWidgets(
      'resolves multiple display terminals directly from timeline.terminals snapshot',
      (tester) async {
        final toolEntry = d.AcpToolCallEntry(
          toolCallId: 'call-multi-term',
          order: 0,
          title: 'Build and test',
          toolKind: d.AcpToolKind.execute,
          status: d.AcpToolStatus.completed,
          content: const [
            d.AcpToolTerminal(terminalId: 't1'),
            d.AcpToolTerminal(terminalId: 't2'),
          ],
        );
        final timeline = d.AcpTimeline(
          entries: [toolEntry],
          terminals: const {
            't1': d.AcpDisplayTerminal(
              terminalId: 't1',
              command: 'dart analyze',
              output: 'No issues found!\n',
              exitStatus: d.AcpDisplayTerminalExitStatus(exitCode: 0),
            ),
            't2': d.AcpDisplayTerminal(
              terminalId: 't2',
              command: 'dart test',
              output: '1 test failed\n',
              exitStatus: d.AcpDisplayTerminalExitStatus(exitCode: 1),
            ),
          },
        );

        final call =
            (mapAcpSessionTimeline(_sessionState(timeline)).single
                    as AcpToolCallEntry)
                .toolCall;
        expect(call.terminalIds, isEmpty);
        expect(call.displayTerminals, hasLength(2));

        await tester.pumpWidget(
          _wrap(AcpToolCallView(toolCall: call, initiallyExpanded: true)),
        );
        await tester.pump();

        expect(find.textContaining('No issues found!'), findsOneWidget);
        expect(find.textContaining('1 test failed'), findsOneWidget);
        expect(find.text('exit 1'), findsOneWidget);
      },
    );
  });

  group('Item 6a — plan_update type: "file"', () {
    testWidgets(
      'maps file:// plan_update preserving uri and path and renders Open plan file button',
      (tester) async {
        final builder = d.AcpTimelineBuilder(recordTimestamps: false)
          ..apply(
            d.AcpSessionUpdate.fromJson({
              'sessionUpdate': 'plan_update',
              'plan': {
                'type': 'file',
                'planId': 'plan-file-1',
                'uri': 'file:///workspace/plans/migration.md',
              },
            }),
          );

        final entries = mapAcpSessionTimeline(
          _sessionState(builder.snapshot()),
        );
        final planEntry = entries.single as AcpPlanEntry;
        expect(planEntry.plan.uri, 'file:///workspace/plans/migration.md');
        expect(planEntry.plan.path, '/workspace/plans/migration.md');
        expect(planEntry.plan.markdown, isNull);
        expect(planEntry.plan.isFileReference, isTrue);

        expect(
          buildAcpConversationPreview(entries),
          'Plan file: /workspace/plans/migration.md',
        );
        final exported = _export(entries);
        expect(exported.markdown, contains('**Plan file**'));
        expect(
          exported.markdown,
          contains('file:///workspace/plans/migration.md'),
        );

        final opened = <AcpToolLocation>[];
        await tester.pumpWidget(
          _wrap(AcpPlanView(plan: planEntry.plan, onOpenLocation: opened.add)),
        );
        await tester.pump();

        expect(find.text('Plan file'), findsOneWidget);
        expect(find.text('migration.md'), findsOneWidget);
        expect(find.text('/workspace/plans/migration.md'), findsOneWidget);
        expect(find.text('0/0'), findsNothing);
        expect(find.textContaining('Plan file: file://'), findsNothing);
        expect(find.text('Open plan file'), findsOneWidget);

        await tester.tap(find.text('Open plan file'));
        expect(opened, [
          const AcpToolLocation(path: '/workspace/plans/migration.md'),
        ]);
      },
    );

    testWidgets(
      'renders non-file:// plan_update URI cleanly without Open plan file button',
      (tester) async {
        final builder = d.AcpTimelineBuilder(recordTimestamps: false)
          ..apply(
            d.AcpSessionUpdate.fromJson({
              'sessionUpdate': 'plan_update',
              'plan': {
                'type': 'file',
                'planId': 'plan-https-1',
                'uri': 'https://docs.example.com/plans/q4.md',
              },
            }),
          );

        final entries = mapAcpSessionTimeline(
          _sessionState(builder.snapshot()),
        );
        final plan = (entries.single as AcpPlanEntry).plan;
        expect(plan.uri, 'https://docs.example.com/plans/q4.md');
        expect(plan.path, isNull);
        expect(plan.isFileReference, isTrue);

        final tappedLinks = <String?>[];
        await tester.pumpWidget(
          _wrap(
            AcpPlanView(
              plan: plan,
              onOpenLocation: (_) {},
              onTapLink: (_, href, _) => tappedLinks.add(href),
            ),
          ),
        );
        await tester.pump();

        expect(find.text('Plan file'), findsOneWidget);
        expect(
          find.text('https://docs.example.com/plans/q4.md'),
          findsOneWidget,
        );
        expect(find.text('Open plan file'), findsNothing);
        expect(find.text('Open plan link'), findsOneWidget);

        await tester.tap(find.text('Open plan link'));
        expect(tappedLinks, ['https://docs.example.com/plans/q4.md']);
      },
    );
  });

  group(
    'Item 3c — Mistral Vibe category: "thinking" and unknown categories',
    () {
      testWidgets(
        'orders thinking/thought_level as Thinking before Permissions and formats unknown snake_case/_-prefixed categories',
        (tester) async {
          await tester.pumpWidget(
            _wrap(
              AcpConfigOptionControls(
                options: const [
                  AcpBooleanConfigOption(
                    id: 'perm',
                    name: 'Auto approve',
                    category: 'permissions',
                    currentValue: false,
                  ),
                  AcpSelectConfigOption(
                    id: 'reasoning',
                    name: 'Reasoning effort',
                    category: 'thinking',
                    currentValue: 'medium',
                    options: [
                      AcpConfigValue(value: 'low', name: 'Low'),
                      AcpConfigValue(value: 'medium', name: 'Medium'),
                      AcpConfigValue(value: 'high', name: 'High'),
                    ],
                  ),
                  AcpSelectConfigOption(
                    id: 'thought_lvl',
                    name: 'Thought budget',
                    category: 'thought_level',
                    currentValue: 'auto',
                    options: [AcpConfigValue(value: 'auto', name: 'Auto')],
                  ),
                  AcpBooleanConfigOption(
                    id: 'vibe_compact',
                    name: 'Auto compact',
                    category: '_vibe_auto_compact',
                    currentValue: true,
                  ),
                  AcpBooleanConfigOption(
                    id: 'ctx_win',
                    name: 'Extended window',
                    category: 'context_window',
                    currentValue: false,
                  ),
                  AcpBooleanConfigOption(
                    id: 'blank_cat',
                    name: 'Fallback option',
                    category: '___',
                    currentValue: false,
                  ),
                ],
                onSetConfigOption: (_, _) async {},
              ),
            ),
          );
          await tester.pump();

          // Both 'thinking' and 'thought_level' group under a single 'Thinking' header.
          expect(find.text('Thinking'), findsOneWidget);
          expect(find.text('Permissions'), findsOneWidget);
          expect(find.text('Vibe auto compact'), findsOneWidget);
          expect(find.text('Context window'), findsOneWidget);
          expect(find.text('Other'), findsOneWidget);

          // 'Thinking' appears above 'Permissions'.
          final thinkingY = tester.getTopLeft(find.text('Thinking')).dy;
          final permissionsY = tester.getTopLeft(find.text('Permissions')).dy;
          expect(thinkingY, lessThan(permissionsY));
        },
      );
    },
  );
}
