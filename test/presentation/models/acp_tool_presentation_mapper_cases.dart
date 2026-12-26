// ignore_for_file: public_member_api_docs

import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_session_keys.dart';
import 'package:monkeyssh/domain/models/acp_session_state.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/models/acp_updates.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart' as p;
import 'package:monkeyssh/presentation/models/acp_timeline_mapper.dart';
import 'package:monkeyssh/presentation/models/acp_tool_presentation_mapper.dart'
    show countAcpDiffChanges;

AcpSessionState _stateForTool(AcpToolCallEntry entry) {
  final now = DateTime.utc(2026, 3, 1, 12);
  return AcpSessionState(
    key: AcpSessionKey.of(
      hostId: 1,
      providerId: 'claude',
      bridgeId: 'bridge',
      acpSessionId: 'session',
    ),
    providerLabel: 'Claude',
    cwd: '/workspace',
    status: AcpConnectionStatus.ready,
    createdAt: now,
    lastActivityAt: now,
    timeline: AcpTimeline(entries: [entry]),
  );
}

p.AcpToolCall _mapOne(AcpToolCallEntry entry) =>
    (mapAcpSessionTimeline(_stateForTool(entry)).single as p.AcpToolCallEntry)
        .toolCall;

void registerAcpToolPresentationMapperTests() {
  group('acp_tool_presentation_mapper', () {
    test('maps live command execution with _meta.terminal_output and preserves rawOutput exitCode/stderr alongside content text', () {
      final started = DateTime.utc(2026, 3, 1, 12);
      final updated = DateTime.utc(2026, 3, 1, 12, 0, 4);
      final builder = AcpTimelineBuilder(clock: () => started)
        ..apply(
          const AcpToolCallUpdate(
            toolCallId: 'cmd-1',
            isInitial: true,
            title: 'Run tests',
            toolKind: AcpToolKind.execute,
            status: AcpToolStatus.inProgress,
            rawInput: {
              'command': 'flutter test test/widget_test.dart',
              'description': 'Run widget tests',
            },
            meta: {
              'claudeCode': {'toolName': 'Bash'},
              'terminal_info': {
                'terminal_id': 'term-9',
                'cwd': '/workspace/monkeyssh',
              },
            },
          ),
        )
        ..apply(
          const AcpToolCallUpdate(
            toolCallId: 'cmd-1',
            status: AcpToolStatus.inProgress,
            meta: {
              'terminal_output': {
                'terminal_id': 'term-9',
                'data': '00:01 +5: All tests passed!\n',
              },
            },
          ),
        );

      final runningEntry =
          builder.snapshot().entries.single as AcpToolCallEntry;
      final runningCall = _mapOne(runningEntry);
      expect(runningCall.name, 'Bash');
      expect(runningCall.subject, 'flutter test test/widget_test.dart');
      expect(runningCall.isStreaming, isTrue);
      expect(runningCall.startedAt, started);
      expect(runningCall.completedAt, isNull);
      expect(runningCall.presentation, isA<p.AcpCommandToolPresentation>());
      final livePres =
          runningCall.presentation! as p.AcpCommandToolPresentation;
      expect(livePres.command, 'flutter test test/widget_test.dart');
      expect(livePres.cwd, '/workspace/monkeyssh');
      expect(livePres.description, 'Run widget tests');
      expect(livePres.terminalId, 'term-9');
      expect(livePres.streamedOutput, '00:01 +5: All tests passed!\n');
      expect(livePres.isLiveOutput, isTrue);

      // Now complete with both content text AND structured rawOutput metadata.
      final completedEntry = runningEntry.merge(
        const AcpToolCallUpdate(
          toolCallId: 'cmd-1',
          status: AcpToolStatus.failed,
          content: [
            AcpToolContentBlock(content: AcpTextContent('1 test failed')),
          ],
          rawOutput: {
            'exitCode': 2,
            'stderr': 'AssertionError: expected true',
            'interrupted': false,
          },
        ),
        timestamp: updated,
      );
      final doneCall = _mapOne(completedEntry);
      expect(doneCall.isStreaming, isFalse);
      expect(doneCall.duration, const Duration(seconds: 4));
      final donePres = doneCall.presentation! as p.AcpCommandToolPresentation;
      expect(donePres.stdout, '1 test failed');
      expect(donePres.primaryOutput, contains('All tests passed!'));
      expect(donePres.primaryOutput, contains('1 test failed'));
      expect(donePres.stderr, 'AssertionError: expected true');
      expect(donePres.exitCode, 2);
      expect(donePres.interrupted, isFalse);
      expect(donePres.isLiveOutput, isFalse);
    });

    test('a display terminal from _meta.terminal_info is not a client-run terminal', () {
      // Claude Code and Codex mark a command's tool call with a `terminal`
      // content block under the id they announce in `_meta.terminal_info`,
      // then stream the output in `_meta` rather than over `terminal/create`.
      final builder = AcpTimelineBuilder()
        ..apply(
          const AcpToolCallUpdate(
            toolCallId: 'toolu_1',
            isInitial: true,
            title: 'ls -la',
            toolKind: AcpToolKind.execute,
            status: AcpToolStatus.inProgress,
            rawInput: {'command': 'ls -la'},
            content: [AcpToolTerminal(terminalId: 'toolu_1')],
            meta: {
              'terminal_info': {'terminal_id': 'toolu_1'},
            },
          ),
        )
        ..apply(
          const AcpToolCallUpdate(
            toolCallId: 'toolu_1',
            meta: {
              'terminal_output': {
                'terminal_id': 'toolu_1',
                'data': 'total 0\n',
              },
            },
          ),
        );
      var call = _mapOne(builder.snapshot().entries.single as AcpToolCallEntry);
      expect(call.terminalIds, isEmpty);
      var presentation = call.presentation! as p.AcpCommandToolPresentation;
      expect(presentation.terminalId, 'toolu_1');
      expect(presentation.primaryOutput, 'total 0\n');
      expect(presentation.isLiveOutput, isTrue);

      builder.apply(
        const AcpToolCallUpdate(
          toolCallId: 'toolu_1',
          status: AcpToolStatus.completed,
          content: [AcpToolTerminal(terminalId: 'toolu_1')],
          meta: {
            'terminal_output': {
              'terminal_id': 'toolu_1',
              'data': 'drwxr-xr-x .\n',
            },
            'terminal_exit': {'terminal_id': 'toolu_1', 'exit_code': 0},
          },
        ),
      );
      call = _mapOne(builder.snapshot().entries.single as AcpToolCallEntry);
      expect(call.terminalIds, isEmpty);
      presentation = call.presentation! as p.AcpCommandToolPresentation;
      expect(presentation.primaryOutput, 'total 0\ndrwxr-xr-x .\n');
      expect(presentation.exitCode, 0);

      // A terminal this client created keeps resolving through the client.
      final clientRun = _mapOne(
        AcpToolCallEntry(
          toolCallId: 'run',
          order: 0,
          title: 'npm test',
          toolKind: AcpToolKind.execute,
          content: const [AcpToolTerminal(terminalId: 'acp-terminal-1')],
        ),
      );
      expect(clientRun.terminalIds, ['acp-terminal-1']);
    });

    test('synthesizes AcpEditToolPresentation from old_string/new_string without discarding rawOutput', () {
      final call = _mapOne(
        AcpToolCallEntry(
          toolCallId: 'edit-1',
          order: 0,
          title: 'Edit file',
          name: 'Edit',
          toolKind: AcpToolKind.edit,
          status: AcpToolStatus.completed,
          rawInput: const {
            'file_path': 'lib/main.dart',
            'old_string': 'const title = "Old";',
            'new_string': 'const title = "New";\nconst version = 2;',
          },
          rawOutput: const {'ok': true},
        ),
      );

      expect(call.subject, 'lib/main.dart');
      expect(call.rawOutput, isNotNull);
      expect(call.diffs, hasLength(1));
      expect(call.diffs.single.path, 'lib/main.dart');
      expect(call.presentation, isA<p.AcpEditToolPresentation>());
      final edit = call.presentation! as p.AcpEditToolPresentation;
      expect(edit.diffs, hasLength(1));
      expect(edit.addedLines, 2);
      expect(edit.removedLines, 1);
      expect(edit.isNewFile, isFalse);
    });

    test(
      'synthesizes multi-edit diffs from edits[] and Write new-file diff',
      () {
        final multiEdit = _mapOne(
          AcpToolCallEntry(
            toolCallId: 'edit-multi',
            order: 0,
            name: 'MultiEdit',
            toolKind: AcpToolKind.edit,
            status: AcpToolStatus.completed,
            rawInput: const {
              'file_path': 'lib/app.dart',
              'edits': [
                {'old_str': 'a = 1', 'new_str': 'a = 2'},
                {'oldText': 'b = 1', 'newText': 'b = 3'},
              ],
            },
          ),
        );
        expect(multiEdit.diffs, hasLength(2));
        final multiPres = multiEdit.presentation! as p.AcpEditToolPresentation;
        expect(multiPres.addedLines, 2);
        expect(multiPres.removedLines, 2);

        final writeCall = _mapOne(
          AcpToolCallEntry(
            toolCallId: 'write-1',
            order: 0,
            name: 'Write',
            toolKind: AcpToolKind.edit,
            status: AcpToolStatus.completed,
            rawInput: const {
              'file_path': 'lib/new_file.dart',
              'content': 'void main() {}\n',
            },
          ),
        );
        expect(writeCall.diffs, hasLength(1));
        final writePres = writeCall.presentation! as p.AcpEditToolPresentation;
        expect(writePres.isNewFile, isTrue);
        expect(writePres.addedLines, greaterThanOrEqualTo(1));
        expect(writePres.removedLines, 0);
      },
    );

    test('drops the time stamps of plain diff output from its paths', () {
      String path(String oldFile, String newFile) => _mapOne(
        AcpToolCallEntry(
          toolCallId: 'plain-diff',
          order: 0,
          toolKind: AcpToolKind.edit,
          status: AcpToolStatus.completed,
          content: [
            AcpToolContentBlock(
              content: AcpTextContent(
                '--- $oldFile\t2026-01-01 12:00:00.000000000 +0000\n'
                '+++ $newFile\t2026-01-02 12:00:00.000000000 +0000\n'
                '@@ -1 +1 @@\n'
                '-one\n'
                '+two',
              ),
            ),
          ],
        ),
      ).diffs.single.path;

      expect(path('old.txt', 'new file.txt'), 'new file.txt');
      expect(path('old.txt', '/dev/null'), 'old.txt');
    });

    for (final (name, before, rawOutput, streamed, stdout) in [
      ('exit code', 'On branch main', {'exitCode': 1}, null, 'On branch main'),
      (
        'distinct stdout',
        'On branch main',
        {'exitCode': 1, 'stdout': 'Done'},
        null,
        'On branch main\nDone',
      ),
      (
        'stdout already contains the text',
        'On branch main',
        {'exitCode': 1, 'stdout': 'On branch main\nDone'},
        null,
        'On branch main\nDone',
      ),
      (
        'stream already contains the text',
        'On branch main',
        {'exitCode': 1, 'stdout': 'Done'},
        'On branch main\n--- a',
        'Done',
      ),
      (
        'stderr already contains the text',
        'denied',
        {'exitCode': 1, 'stdout': 'Done', 'stderr': 'denied'},
        null,
        'Done',
      ),
      (
        'colored stream with Windows line endings',
        'On branch main\nClean',
        {'exitCode': 1, 'stdout': 'Done'},
        '\x1B[32mOn branch main\x1B[0m\r\nClean\r\n--- a',
        'Done',
      ),
      (
        'colored stdout keeps its formatting',
        'On branch main',
        {'exitCode': 1, 'stdout': 'On \x1B[32mbranch\x1B[0m main\r\nDone'},
        null,
        'On \x1B[32mbranch\x1B[0m main\r\nDone',
      ),
      (
        'colored preamble already in stderr',
        'On \x1B[32mbranch\x1B[0m main',
        {'exitCode': 1, 'stdout': 'Done', 'stderr': 'On branch main'},
        null,
        'Done',
      ),
      ('same error', 'denied', {'exitCode': 1, 'stderr': 'denied'}, null, null),
      ('same stream', 'On main', {'exitCode': 1}, 'On main\n--- a', null),
      (
        'text that looks like a batch',
        '{"calls":[{"tool":"lint","status":"completed"}]}',
        {'exitCode': 1},
        null,
        '{"calls":[{"tool":"lint","status":"completed"}]}',
      ),
    ]) {
      test('a command with several diffs keeps its result: $name', () {
        final call = _mapOne(
          AcpToolCallEntry(
            toolCallId: 'failed',
            order: 0,
            toolKind: AcpToolKind.execute,
            status: AcpToolStatus.failed,
            rawOutput: rawOutput,
            streamedTerminalOutput: streamed,
            content: [
              AcpToolContentBlock(
                content: AcpTextContent(
                  '$before\n'
                  '--- a/a.txt\n+++ b/a.txt\n@@ -1 +1 @@\n-one\n+two\n'
                  '--- a/b.txt\n+++ b/b.txt\n@@ -1 +1 @@\n-one\n+two\n',
                ),
              ),
            ],
          ),
        );
        final shell = call.presentation! as p.AcpCommandToolPresentation;
        expect(shell.exitCode, 1);
        expect(shell.stdout, stdout);
      });
    }

    for (final (tool, kind) in [
      ('edit', AcpToolKind.edit),
      ('command', AcpToolKind.execute),
    ]) {
      String diff(String file) =>
          '--- a/$file\n+++ b/$file\n@@ -1 +1 @@\n-one\n+two\n';
      String patch(String file) => '*** Update File: $file\n@@\n-one\n+two\n';
      for (final (name, output) in [
        (
          'git diffs',
          'diff --git a/a.txt b/a.txt\n${diff('a.txt')}'
              'diff --git a/b.txt b/b.txt\n${diff('b.txt')}',
        ),
        ('plain diffs', '${diff('a.txt')}${diff('b.txt')}'),
        (
          'plain diffs with CRLF',
          '${diff('a.txt')}${diff('b.txt')}'.replaceAll('\n', '\r\n'),
        ),
        (
          'Codex patches',
          '*** Begin Patch\n${patch('a.txt')}${patch('b.txt')}*** End Patch',
        ),
        ('bare Codex patches', '${patch('a.txt')}${patch('b.txt')}'),
      ]) {
        test('keeps the text before several $name of a $tool call', () {
          // Neither line may count as an added line or name a file.
          const before = '+ git status\n+++ On branch main';
          final call = _mapOne(
            AcpToolCallEntry(
              toolCallId: 'status-and-diff',
              order: 0,
              toolKind: kind,
              status: AcpToolStatus.completed,
              content: [
                AcpToolContentBlock(
                  content: AcpTextContent('$before\n$output'),
                ),
              ],
            ),
          );

          expect(call.diffs.map((d) => d.path), ['a.txt', 'b.txt']);
          expect(countAcpDiffChanges(call.diffs), (added: 2, removed: 2));
          expect(call.rawOutput, isNull);
          expect(switch (call.presentation) {
            final p.AcpCommandToolPresentation shell => shell.primaryOutput,
            final p.AcpEditToolPresentation edit => edit.textBeforeDiffs,
            _ => null,
          }, before);
        });
      }
    }

    test(
      'parses multi-file diff --git output and Codex apply_patch format',
      () {
        final gitDiffCall = _mapOne(
          AcpToolCallEntry(
            toolCallId: 'git-diff',
            order: 0,
            toolKind: AcpToolKind.edit,
            status: AcpToolStatus.completed,
            content: const [
              AcpToolContentBlock(
                content: AcpTextContent(
                  'diff --git a/lib/a.dart b/lib/a.dart\n'
                  '--- a/lib/a.dart\n'
                  '+++ b/lib/a.dart\n'
                  '@@ -1 +1 @@\n'
                  '-one\n'
                  '+two\n'
                  'diff --git a/lib/b.dart b/lib/b.dart\n'
                  '--- a/lib/b.dart\n'
                  '+++ b/lib/b.dart\n'
                  '@@ -1 +1 @@\n'
                  '-three\n'
                  '+four',
                ),
              ),
            ],
          ),
        );
        expect(gitDiffCall.diffs.map((d) => d.path), [
          'lib/a.dart',
          'lib/b.dart',
        ]);
        expect(gitDiffCall.rawOutput, isNull);
        final gitPres = gitDiffCall.presentation! as p.AcpEditToolPresentation;
        expect(gitPres.addedLines, 2);
        expect(gitPres.removedLines, 2);

        final codexCall = _mapOne(
          AcpToolCallEntry(
            toolCallId: 'codex-patch',
            order: 0,
            name: 'apply_patch',
            toolKind: AcpToolKind.edit,
            status: AcpToolStatus.completed,
            rawInput: const {
              'patch':
                  '*** Begin Patch\n'
                  '*** Update File: lib/foo.dart\n'
                  '@@\n'
                  '-oldLine();\n'
                  '+newLine();\n'
                  '*** Add File: lib/bar.dart\n'
                  '+void bar() {}\n'
                  '*** End Patch',
            },
          ),
        );
        expect(codexCall.diffs.map((d) => d.path), [
          'lib/foo.dart',
          'lib/bar.dart',
        ]);
        final codexPres = codexCall.presentation! as p.AcpEditToolPresentation;
        expect(codexPres.addedLines, 2);
        expect(codexPres.removedLines, 1);
      },
    );

    test('maps AcpReadToolPresentation with language detection and numbered line range', () {
      final call = _mapOne(
        AcpToolCallEntry(
          toolCallId: 'read-1',
          order: 0,
          name: 'Read',
          toolKind: AcpToolKind.read,
          status: AcpToolStatus.completed,
          rawInput: const {
            'file_path': 'lib/domain/service.dart',
            'offset': 10,
            'limit': 3,
          },
          content: const [
            AcpToolContentBlock(
              content: AcpTextContent(
                '    10→void run() {\n'
                '    11→  print("hi");\n'
                '    12→}\n',
              ),
            ),
          ],
        ),
      );
      expect(call.subject, 'lib/domain/service.dart');
      expect(call.presentation, isA<p.AcpReadToolPresentation>());
      final read = call.presentation! as p.AcpReadToolPresentation;
      expect(read.filePath, 'lib/domain/service.dart');
      expect(read.language, 'dart');
      expect(read.startLine, 10);
      expect(read.endLine, 12);
      expect(read.content, contains('void run()'));
      expect(read.content, isNot(contains('10→')));
    });

    test(
      'maps view_image and capitalized Path inputs to AcpReadToolPresentation',
      () {
        final viewImage = _mapOne(
          AcpToolCallEntry(
            toolCallId: 'view-img-1',
            order: 0,
            name: 'view_image',
            toolKind: AcpToolKind.other,
            status: AcpToolStatus.completed,
            rawInput: const {'image_path': '/tmp/screenshot.png'},
          ),
        );
        expect(viewImage.subject, '/tmp/screenshot.png');
        expect(viewImage.presentation, isA<p.AcpReadToolPresentation>());
        expect(
          (viewImage.presentation! as p.AcpReadToolPresentation).filePath,
          '/tmp/screenshot.png',
        );

        final capitalizedPath = _mapOne(
          AcpToolCallEntry(
            toolCallId: 'read-cap-path',
            order: 1,
            name: 'read_file',
            toolKind: AcpToolKind.read,
            status: AcpToolStatus.completed,
            rawInput: const {'Path': '/tmp/diagram.png'},
          ),
        );
        expect(capitalizedPath.subject, '/tmp/diagram.png');
        expect(capitalizedPath.presentation, isA<p.AcpReadToolPresentation>());
        expect(
          (capitalizedPath.presentation! as p.AcpReadToolPresentation).filePath,
          '/tmp/diagram.png',
        );

        final titleOnly = _mapOne(
          AcpToolCallEntry(
            toolCallId: 'view-title-only',
            order: 2,
            title: 'View Image /tmp/title-only.png',
            toolKind: AcpToolKind.other,
            status: AcpToolStatus.completed,
            locations: const [AcpToolLocation(path: '/tmp/title-only.png')],
          ),
        );
        expect(titleOnly.presentation, isA<p.AcpReadToolPresentation>());
        expect(
          (titleOnly.presentation! as p.AcpReadToolPresentation).filePath,
          '/tmp/title-only.png',
        );
      },
    );

    test(
      'maps AcpSearchToolPresentation from grep lines and structured matches',
      () {
        final grepCall = _mapOne(
          AcpToolCallEntry(
            toolCallId: 'grep-1',
            order: 0,
            name: 'Grep',
            toolKind: AcpToolKind.search,
            status: AcpToolStatus.completed,
            rawInput: const {
              'pattern': 'terminal_output',
              'path': 'lib/domain',
              'glob': '*.dart',
            },
            content: const [
              AcpToolContentBlock(
                content: AcpTextContent(
                  'lib/domain/services/acp_client.dart:74:  "terminal_output": true,\n'
                  'lib/domain/models/acp_timeline.dart:610:  extractTerminalOutput(meta)\n',
                ),
              ),
            ],
          ),
        );
        expect(grepCall.presentation, isA<p.AcpSearchToolPresentation>());
        final search = grepCall.presentation! as p.AcpSearchToolPresentation;
        expect(search.pattern, 'terminal_output');
        expect(search.scopePath, 'lib/domain');
        expect(search.glob, '*.dart');
        expect(search.matches, hasLength(2));
        expect(
          search.matches.first.path,
          'lib/domain/services/acp_client.dart',
        );
        expect(search.matches.first.line, 74);
        expect(search.matches.first.preview, contains('terminal_output'));
        expect(search.totalMatchCount, 2);
        expect(search.truncated, isFalse);
      },
    );

    test(
      'maps AcpFetchToolPresentation with URL, host, and markdown detection',
      () {
        final fetchCall = _mapOne(
          AcpToolCallEntry(
            toolCallId: 'fetch-1',
            order: 0,
            name: 'WebFetch',
            toolKind: AcpToolKind.fetch,
            status: AcpToolStatus.completed,
            rawInput: const {
              'url': 'https://docs.flutter.dev/testing/overview',
              'prompt': 'Summarize widget testing',
            },
            content: const [
              AcpToolContentBlock(
                content: AcpTextContent(
                  '# Testing Flutter apps\n\n- Unit tests\n- Widget tests\n',
                ),
              ),
            ],
          ),
        );
        expect(fetchCall.subject, 'https://docs.flutter.dev/testing/overview');
        expect(fetchCall.presentation, isA<p.AcpFetchToolPresentation>());
        final fetch = fetchCall.presentation! as p.AcpFetchToolPresentation;
        expect(fetch.url, 'https://docs.flutter.dev/testing/overview');
        expect(fetch.host, 'docs.flutter.dev');
        expect(fetch.prompt, 'Summarize widget testing');
        expect(fetch.isMarkdown, isTrue);
        expect(fetch.content, contains('# Testing Flutter apps'));
      },
    );

    test(
      'maps AcpBatchToolPresentation from Fabric progress calls payload',
      () {
        final batchCall = _mapOne(
          AcpToolCallEntry(
            toolCallId: 'batch-1',
            order: 0,
            title: 'Batch operations',
            status: AcpToolStatus.completed,
            rawOutput: const {
              'summary': 'Checked 2 files',
              'calls': [
                {
                  'tool': 'read_file',
                  'status': 'completed',
                  'args': {'path': 'lib/a.dart'},
                },
                {
                  'tool': 'grep',
                  'status': 'failed',
                  'args': {'pattern': 'TODO'},
                  'error': 'timed out',
                },
              ],
            },
          ),
        );
        expect(batchCall.presentation, isA<p.AcpBatchToolPresentation>());
        final batch = batchCall.presentation! as p.AcpBatchToolPresentation;
        expect(batch.summary, 'Checked 2 files');
        expect(batch.items, hasLength(2));
        expect(batch.items.first.tool, 'read_file');
        expect(batch.items.first.status, p.AcpToolStatus.completed);
        expect(batch.items.first.subject, 'lib/a.dart');
        expect(batch.items.last.tool, 'grep');
        expect(batch.items.last.status, p.AcpToolStatus.failed);
        expect(batch.items.last.detail, 'timed out');
      },
    );

    test('maps AcpStructuredToolPresentation for generic MCP tools with path/multiline flags and structured output', () {
      final mcpCall = _mapOne(
        AcpToolCallEntry(
          toolCallId: 'mcp-1',
          order: 0,
          title: 'Inspect repo',
          name: 'mcp__github__get_issue',
          toolKind: AcpToolKind.other,
          status: AcpToolStatus.completed,
          rawInput: const {
            'repo': 'depoll/MonkeySSH',
            'file_path': 'lib/main.dart',
            'notes': 'line 1\nline 2',
          },
          rawOutput: const {'state': 'open', 'comments': 4},
        ),
      );
      expect(mcpCall.presentation, isA<p.AcpStructuredToolPresentation>());
      final structured =
          mcpCall.presentation! as p.AcpStructuredToolPresentation;
      final byKey = {for (final field in structured.inputs) field.key: field};
      expect(byKey['repo']?.value, 'depoll/MonkeySSH');
      expect(byKey['file_path']?.isPath, isTrue);
      expect(byKey['notes']?.isMultiline, isTrue);
      expect(structured.outputIsJson, isTrue);
      expect(
        structured.outputFields.map((f) => f.key),
        containsAll(['state', 'comments']),
      );
    });

    test('extracts tool reason with priority: top-level > _meta > rawInput', () {
      // 1. Top-level reason takes precedence over _meta and rawInput.
      final topLevel = _mapOne(
        AcpToolCallEntry(
          toolCallId: 'reason-top',
          order: 0,
          title: 'Run tests',
          toolKind: AcpToolKind.execute,
          status: AcpToolStatus.completed,
          reason: 'Verify   login\n  regression',
          meta: const {'reason': 'Meta reason'},
          rawInput: const {
            'command': 'flutter test',
            'description': 'Input description',
          },
        ),
      );
      expect(topLevel.reason, 'Verify login regression');

      // 2. _meta top-level reason beats provider-nested _meta and rawInput.
      final metaTop = _mapOne(
        AcpToolCallEntry(
          toolCallId: 'reason-meta',
          order: 0,
          title: 'Search code',
          toolKind: AcpToolKind.search,
          status: AcpToolStatus.completed,
          meta: const {
            'explanation': 'Locate all ACP update parsers',
            'claudeCode': {'description': 'Nested description'},
          },
          rawInput: const {'pattern': 'AcpSessionUpdate'},
        ),
      );
      expect(metaTop.reason, 'Locate all ACP update parsers');

      // 3. Provider-nested _meta (e.g. _meta.claudeCode.description).
      final metaNested = _mapOne(
        AcpToolCallEntry(
          toolCallId: 'reason-meta-nested',
          order: 0,
          title: 'Edit file',
          toolKind: AcpToolKind.edit,
          status: AcpToolStatus.completed,
          meta: const {
            'claudeCode': {
              'toolName': 'Edit',
              'description': 'Add null check before parsing header',
            },
          },
          rawInput: const {'file_path': 'lib/parser.dart'},
        ),
      );
      expect(metaNested.reason, 'Add null check before parsing header');

      final metaGenericProvider = _mapOne(
        AcpToolCallEntry(
          toolCallId: 'reason-meta-generic',
          order: 0,
          title: 'Run shell',
          toolKind: AcpToolKind.execute,
          status: AcpToolStatus.completed,
          meta: const {
            'customAgent': {
              'toolName': 'Bash',
              'description': 'Verify formatting across workspace',
            },
          },
          rawInput: const {'command': 'dart format --output=none .'},
        ),
      );
      expect(metaGenericProvider.reason, 'Verify formatting across workspace');

      // 4. rawInput across Codex justification, Copilot/MCP toolSummary,
      // purpose, rationale, intent, summary, and Claude description.
      final codex = _mapOne(
        AcpToolCallEntry(
          toolCallId: 'reason-codex',
          order: 0,
          title: 'Shell',
          toolKind: AcpToolKind.execute,
          status: AcpToolStatus.completed,
          rawInput: const {
            'command': 'git diff --stat',
            'justification': 'Inspect uncommitted changes before building',
          },
        ),
      );
      expect(codex.reason, 'Inspect uncommitted changes before building');

      final copilot = _mapOne(
        AcpToolCallEntry(
          toolCallId: 'reason-copilot',
          order: 0,
          title: 'Query PR',
          name: 'mcp__github__get_pr',
          toolKind: AcpToolKind.other,
          status: AcpToolStatus.completed,
          rawInput: const {
            'pr': 1071,
            'toolSummary': 'Check CI status on open pull request',
          },
        ),
      );
      expect(copilot.reason, 'Check CI status on open pull request');
      // Consumed reason key is stripped from structured inputs to avoid dupes.
      final copilotPres =
          copilot.presentation! as p.AcpStructuredToolPresentation;
      expect(copilotPres.inputs.map((f) => f.key), ['pr']);
    });

    test('deduplicates reason against title/subject and ignores non-reason fields', () {
      // Exact match against title (case-insensitive) -> omitted.
      final sameAsTitle = _mapOne(
        AcpToolCallEntry(
          toolCallId: 'dedupe-title',
          order: 0,
          title: 'Run widget tests',
          toolKind: AcpToolKind.execute,
          status: AcpToolStatus.completed,
          rawInput: const {
            'command': 'flutter test',
            'description': '  run widget tests  ',
          },
        ),
      );
      expect(sameAsTitle.reason, isNull);

      // Substring already present in title -> omitted.
      final inTitle = _mapOne(
        AcpToolCallEntry(
          toolCallId: 'dedupe-title-sub',
          order: 0,
          title: 'Bash: Check git status',
          toolKind: AcpToolKind.execute,
          status: AcpToolStatus.completed,
          rawInput: const {
            'command': 'git status',
            'description': 'Check git status',
          },
        ),
      );
      expect(inTitle.reason, isNull);

      // Exact match against subject -> omitted.
      final sameAsSubject = _mapOne(
        AcpToolCallEntry(
          toolCallId: 'dedupe-subject',
          order: 0,
          title: 'Run command',
          toolKind: AcpToolKind.execute,
          status: AcpToolStatus.completed,
          rawInput: const {
            'command': 'flutter analyze',
            'reason': 'flutter analyze',
          },
        ),
      );
      expect(sameAsSubject.reason, isNull);

      // Non-string / blank reason values are ignored.
      final invalidTypes = _mapOne(
        AcpToolCallEntry(
          toolCallId: 'invalid-reason',
          order: 0,
          title: 'Custom tool',
          toolKind: AcpToolKind.other,
          status: AcpToolStatus.completed,
          meta: const {'reason': 42, 'description': '   '},
          rawInput: const {'reason': true, 'purpose': '  ', 'id': 'abc'},
        ),
      );
      expect(invalidTypes.reason, isNull);

      // WebFetch prompt is NOT promoted to reason.
      final webFetch = _mapOne(
        AcpToolCallEntry(
          toolCallId: 'webfetch-prompt',
          order: 0,
          title: 'WebFetch',
          name: 'WebFetch',
          toolKind: AcpToolKind.fetch,
          status: AcpToolStatus.completed,
          rawInput: const {
            'url': 'https://example.dev/docs',
            'prompt': 'Extract all API endpoints and parameters',
          },
        ),
      );
      expect(webFetch.reason, isNull);

      // Long/code-fenced MCP description (e.g. create_issue body) stays in
      // structured inputs instead of being promoted to reason.
      final longBody =
          '## Bug report\n\n```dart\nvoid main() {}\n```\n${'detail ' * 80}';
      final issueCreate = _mapOne(
        AcpToolCallEntry(
          toolCallId: 'mcp-issue',
          order: 0,
          title: 'Create issue',
          name: 'mcp__github__create_issue',
          toolKind: AcpToolKind.other,
          status: AcpToolStatus.completed,
          rawInput: {'title': 'Fix crash', 'description': longBody},
        ),
      );
      expect(issueCreate.reason, isNull);
      final issuePres =
          issueCreate.presentation! as p.AcpStructuredToolPresentation;
      expect(
        issuePres.inputs.map((f) => f.key),
        containsAll(['title', 'description']),
      );

      // Top-level reason also strips matching duplicate input key in structured
      // presentation inputs.
      final topAndInputMatch = _mapOne(
        AcpToolCallEntry(
          toolCallId: 'mcp-top-dedupe',
          order: 0,
          title: 'Sync metadata',
          name: 'mcp__store__sync',
          toolKind: AcpToolKind.other,
          status: AcpToolStatus.completed,
          reason: 'Verify store listing limits',
          rawInput: const {
            'platform': 'ios',
            'description': 'Verify store listing limits',
          },
        ),
      );
      expect(topAndInputMatch.reason, 'Verify store listing limits');
      final syncPres =
          topAndInputMatch.presentation! as p.AcpStructuredToolPresentation;
      expect(syncPres.inputs.map((f) => f.key), ['platform']);
    });

    test('primaryOutput preserves distinct final stdout and deduplicates repeated stream output', () {
      const distinct = p.AcpCommandToolPresentation(
        streamedOutput: 'All tests passed!\n',
        stdout: '1 test failed',
      );
      expect(distinct.primaryOutput, 'All tests passed!\n1 test failed');

      const ansiDuplicate = p.AcpCommandToolPresentation(
        streamedOutput: '\x1B[32mAll tests passed!\x1B[0m\n',
        stdout: 'All tests passed!',
      );
      expect(ansiDuplicate.primaryOutput, '\x1B[32mAll tests passed!\x1B[0m\n');

      const charsetDuplicate = p.AcpCommandToolPresentation(
        streamedOutput: '\x1B[1mdone\x1B(B\x1B[m now\n',
        stdout: 'done now',
      );
      expect(charsetDuplicate.primaryOutput, '\x1B[1mdone\x1B(B\x1B[m now\n');

      const supersetPlain = p.AcpCommandToolPresentation(
        streamedOutput: 'step 1\n',
        stdout: 'step 1\nstep 2\n',
      );
      expect(supersetPlain.primaryOutput, 'step 1\nstep 2\n');

      const supersetAnsi = p.AcpCommandToolPresentation(
        streamedOutput: '\x1B[32mstep 1\x1B[0m\n',
        stdout: 'step 1\nstep 2',
      );
      expect(supersetAnsi.primaryOutput, '\x1B[32mstep 1\x1B[0m\nstep 2');

      const subsetRepeat = p.AcpCommandToolPresentation(
        streamedOutput: 'step 1\nstep 2\n',
        stdout: 'step 2',
      );
      expect(subsetRepeat.primaryOutput, 'step 1\nstep 2\n');
    });

    test('keeps visible ACP content authoritative over raw trace envelopes for generic and batch presentations', () {
      const traceEnvelope = <String, Object?>{
        'calls': [
          {
            'tool': 'grep',
            'status': 'completed',
            'args': {'pattern': 'foo'},
          },
        ],
        'phases': ['plan', 'execute'],
      };

      final plainVisible = _mapOne(
        AcpToolCallEntry(
          toolCallId: 'vis-plain',
          order: 0,
          title: 'Count matches',
          name: 'custom_counter',
          toolKind: AcpToolKind.other,
          status: AcpToolStatus.completed,
          content: const [
            AcpToolContentBlock(content: AcpTextContent('matches: 3')),
          ],
          rawOutput: traceEnvelope,
        ),
      );
      expect(plainVisible.presentation, isA<p.AcpStructuredToolPresentation>());
      final plainPres =
          plainVisible.presentation! as p.AcpStructuredToolPresentation;
      expect(plainPres.outputFields, isEmpty);
      expect(plainPres.outputText, 'matches: 3');

      final jsonVisible = _mapOne(
        AcpToolCallEntry(
          toolCallId: 'vis-json',
          order: 0,
          title: 'Count matches JSON',
          name: 'custom_counter',
          toolKind: AcpToolKind.other,
          status: AcpToolStatus.completed,
          content: const [
            AcpToolContentBlock(content: AcpTextContent('{"matches": 3}')),
          ],
          rawOutput: traceEnvelope,
        ),
      );
      expect(jsonVisible.presentation, isA<p.AcpStructuredToolPresentation>());
      final jsonPres =
          jsonVisible.presentation! as p.AcpStructuredToolPresentation;
      expect(jsonPres.outputFields.map((f) => f.key), ['matches']);
      expect(jsonPres.outputFields.single.value, '3');
    });

    test('accepts root extensionless filenames in grep and file-list search outputs and skips match parsing on failure', () {
      final grepRootFiles = _mapOne(
        AcpToolCallEntry(
          toolCallId: 'grep-root',
          order: 0,
          name: 'Grep',
          toolKind: AcpToolKind.search,
          status: AcpToolStatus.completed,
          rawInput: const {'pattern': 'alpine'},
          content: const [
            AcpToolContentBlock(
              content: AcpTextContent(
                'Dockerfile:12:FROM alpine\n'
                'Makefile:4\n'
                '12:34:56: timestamp should be ignored\n',
              ),
            ),
          ],
        ),
      );
      final grepPres =
          grepRootFiles.presentation! as p.AcpSearchToolPresentation;
      expect(grepPres.matches, hasLength(2));
      expect(grepPres.matches[0].path, 'Dockerfile');
      expect(grepPres.matches[0].line, 12);
      expect(grepPres.matches[0].preview, 'FROM alpine');
      expect(grepPres.matches[1].path, 'Makefile');
      expect(grepPres.matches[1].line, 4);

      final bareFileList = _mapOne(
        AcpToolCallEntry(
          toolCallId: 'glob-root',
          order: 0,
          name: 'Glob',
          toolKind: AcpToolKind.search,
          status: AcpToolStatus.completed,
          rawInput: const {'pattern': '*'},
          content: const [
            AcpToolContentBlock(
              content: AcpTextContent('Dockerfile\nMakefile\nLICENSE\n'),
            ),
          ],
        ),
      );
      final barePres =
          bareFileList.presentation! as p.AcpSearchToolPresentation;
      expect(barePres.matches.map((m) => m.path), [
        'Dockerfile',
        'Makefile',
        'LICENSE',
      ]);

      final structuredFiles = _mapOne(
        AcpToolCallEntry(
          toolCallId: 'structured-root',
          order: 0,
          name: 'Grep',
          toolKind: AcpToolKind.search,
          status: AcpToolStatus.completed,
          rawOutput: const {
            'files': ['Dockerfile', 'Makefile', 'LICENSE'],
          },
        ),
      );
      final structuredPres =
          structuredFiles.presentation! as p.AcpSearchToolPresentation;
      expect(structuredPres.matches.map((m) => m.path), [
        'Dockerfile',
        'Makefile',
        'LICENSE',
      ]);

      final failedSearch = _mapOne(
        AcpToolCallEntry(
          toolCallId: 'grep-fail',
          order: 0,
          name: 'Grep',
          toolKind: AcpToolKind.search,
          status: AcpToolStatus.failed,
          rawInput: const {'pattern': '['},
          rawOutput: 'ENOENT',
        ),
      );
      final failedPres =
          failedSearch.presentation! as p.AcpSearchToolPresentation;
      expect(failedPres.matches, isEmpty);
    });
  });
}
