import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/presentation/models/acp_timeline.dart';
import 'package:monkeyssh/presentation/widgets/acp_tool_call_summary.dart';

void main() {
  AcpToolCall makeCall({
    String id = 'call-1',
    String title = 'Run tool',
    AcpToolKind kind = AcpToolKind.other,
    AcpToolStatus status = AcpToolStatus.completed,
    String? rawInput,
    String? name,
    List<AcpToolLocation> locations = const [],
    List<AcpDiff> diffs = const [],
  }) => AcpToolCall(
    id: id,
    title: title,
    kind: kind,
    status: status,
    rawInput: rawInput,
    name: name,
    locations: locations,
    diffs: diffs,
  );

  AcpToolCallEntry makeEntry({
    String id = 'entry-1',
    String title = 'Run tool',
    AcpToolKind kind = AcpToolKind.other,
    AcpToolStatus status = AcpToolStatus.completed,
    String? rawInput,
    String? name,
    List<AcpToolLocation> locations = const [],
    List<AcpDiff> diffs = const [],
  }) => AcpToolCallEntry(
    id: id,
    toolCall: makeCall(
      id: id,
      title: title,
      kind: kind,
      status: status,
      rawInput: rawInput,
      name: name,
      locations: locations,
      diffs: diffs,
    ),
  );

  group('acpToolCallCompactTarget', () {
    test('prefers first non-empty location with optional line number', () {
      expect(
        acpToolCallCompactTarget(
          makeCall(
            title: 'Read file',
            locations: const [
              AcpToolLocation(path: 'lib/main.dart', line: 42),
              AcpToolLocation(path: 'lib/other.dart', line: 9),
            ],
            diffs: const [AcpDiff(path: 'lib/diff.dart', unifiedDiff: '+a')],
            rawInput: 'command: echo hi',
            name: 'Read',
          ),
        ),
        'lib/main.dart:42',
      );
      expect(
        acpToolCallCompactTarget(
          makeCall(
            title: 'Read file',
            locations: const [AcpToolLocation(path: 'lib/main.dart')],
          ),
        ),
        'lib/main.dart',
      );
      expect(
        acpToolCallCompactTarget(
          makeCall(
            title: 'Edit file',
            locations: const [AcpToolLocation(path: '   ')],
            diffs: const [AcpDiff(path: 'lib/diff.dart', unifiedDiff: '+a')],
          ),
        ),
        'lib/diff.dart',
      );
    });

    test('falls back to diff path, then rawInput subject keys, then line', () {
      expect(
        acpToolCallCompactTarget(
          makeCall(
            title: 'Edit file',
            diffs: const [AcpDiff(path: 'src/app.dart', unifiedDiff: '+x')],
            rawInput: 'command: ignored',
          ),
        ),
        'src/app.dart',
      );

      for (final entry in <String, String>{
        'command: "flutter test"': 'flutter test',
        "CMD: 'git status'": 'git status',
        'file_path: lib/a.dart': 'lib/a.dart',
        'filePath: "lib/b.dart"': 'lib/b.dart',
        'path: /tmp/c.txt': '/tmp/c.txt',
        'abs_path: /tmp/d.txt': '/tmp/d.txt',
        'notebook_path: nb.ipynb': 'nb.ipynb',
        'url: https://example.com': 'https://example.com',
        'pattern: "TODO.*"': 'TODO.*',
        'query: "flutter  sdk"': 'flutter sdk',
      }.entries) {
        expect(
          acpToolCallCompactTarget(
            makeCall(rawInput: 'ignored: 1\n${entry.key}\n'),
          ),
          entry.value,
        );
      }

      expect(
        acpToolCallCompactTarget(
          makeCall(rawInput: 'command: ""\npath: fallback.dart'),
        ),
        'fallback.dart',
      );

      expect(
        acpToolCallCompactTarget(
          makeCall(rawInput: '\n   first   line\twith   spaces  \nsecond line'),
        ),
        'first line with spaces',
      );
    });

    test('falls back to name, truncates to 96 chars, and deduplicates', () {
      expect(acpToolCallCompactTarget(makeCall(name: '  Bash  ')), 'Bash');
      expect(
        acpToolCallCompactTarget(makeCall(title: 'Bash', name: 'Bash')),
        isNull,
      );

      final longCommand = List.filled(120, 'x').join();
      final truncated = acpToolCallCompactTarget(
        makeCall(title: 'Run', rawInput: 'command: $longCommand'),
      );
      expect(truncated, hasLength(96));
      expect(truncated, endsWith('…'));

      expect(
        acpToolCallCompactTarget(
          makeCall(
            title: 'Read LIB/MAIN.DART',
            locations: const [AcpToolLocation(path: 'lib/main.dart')],
          ),
        ),
        isNull,
      );
      expect(
        acpToolCallCompactTarget(
          makeCall(
            title: 'Read lib/main.dart',
            locations: const [AcpToolLocation(path: 'lib/main.dart', line: 12)],
          ),
        ),
        'lib/main.dart:12',
      );
    });
  });

  group('acpToolCallHeaderText', () {
    test('leads with the title when there is no reason', () {
      final header = acpToolCallHeaderText(
        makeCall(title: 'Read file'),
        target: 'lib/main.dart',
        shownBelow: 'lib/main.dart',
      );
      expect(header.headline, 'Read file');
      expect(header.detail, 'lib/main.dart');
      expect(header.headlineIsReason, isFalse);
    });

    test('leads with the reason and demotes the title and target', () {
      final header = acpToolCallHeaderText(
        AcpToolCall(
          id: 'call-1',
          title: 'Run tests',
          reason: 'Check the auth middleware',
        ),
        target: 'flutter test',
      );
      expect(header.headline, 'Check the auth middleware');
      expect(header.detail, 'Run tests · flutter test');
      expect(header.headlineIsReason, isTrue);
    });

    test('collapses whitespace in a multi-line title', () {
      final header = acpToolCallHeaderText(
        AcpToolCall(
          id: 'call-1',
          title: 'cat <<EOF > notes.md\nhello\nEOF',
          reason: 'Write the notes file',
        ),
        target: null,
      );
      expect(header.detail, 'cat <<EOF > notes.md hello EOF');
    });

    test('leaves out the parts the body already prints', () {
      // Claude Code titles a shell call with the command itself.
      final claude = acpToolCallHeaderText(
        AcpToolCall(
          id: 'call-1',
          title: 'git status --short',
          reason: 'Show working tree status',
        ),
        target: null,
        shownBelow: '  git status\n--short ',
      );
      expect(claude.headline, 'Show working tree status');
      expect(claude.detail, isNull);

      final titled = acpToolCallHeaderText(
        AcpToolCall(
          id: 'call-2',
          title: 'Run tests',
          reason: 'Check the auth middleware',
        ),
        target: 'flutter test test/a…',
        shownBelow: 'flutter test test/auth_test.dart',
      );
      expect(titled.detail, 'Run tests');
    });
  });

  group('acpToolCallDiffStats & acpFormatDiffTally', () {
    test('counts additions and deletions while ignoring diff headers', () {
      expect(acpToolCallDiffStats(makeCall()), (additions: 0, deletions: 0));

      final call = makeCall(
        diffs: const [
          AcpDiff(
            path: 'a.dart',
            unifiedDiff:
                'diff --git a/a.dart b/a.dart\n'
                'index 1111111..2222222 100644\n'
                '--- a/a.dart\n'
                '+++ b/a.dart\n'
                '@@ -1,2 +1,3 @@\n'
                ' keep\n'
                '---\n'
                '+added\n'
                '+++\n'
                '\\ No newline at end of file\n'
                '--- a/b.dart\n'
                '+++ b/b.dart\n',
          ),
          AcpDiff(
            path: 'c.dart',
            unifiedDiff:
                '--- a/c.dart\n'
                '+++ b/c.dart\n'
                '-old\n'
                '+new1\n'
                '+new2\n',
          ),
        ],
      );

      final first = acpToolCallDiffStats(call);
      final second = acpToolCallDiffStats(call);
      expect(first, (additions: 4, deletions: 2));
      expect(second, first);
    });

    test('acpFormatDiffTally formats combinations cleanly', () {
      expect(acpFormatDiffTally(additions: 0, deletions: 0), isNull);
      expect(acpFormatDiffTally(additions: 3, deletions: 0), '+3');
      expect(acpFormatDiffTally(additions: 0, deletions: 5), '-5');
      expect(acpFormatDiffTally(additions: 3, deletions: 5), '+3 -5');
    });
  });

  group('acpSummarizeToolCallGroup', () {
    test('handles empty groups', () {
      final summary = acpSummarizeToolCallGroup(const []);
      expect(summary.totalCount, 0);
      expect(summary.headline, '0 tools');
      expect(summary.semanticsLabel, '0 tools');
      expect(summary.isActive, isFalse);
      expect(summary.allCancelled, isFalse);
      expect(summary.diffTally, isNull);
    });

    test('formats homogeneous headlines for every AcpToolKind', () {
      const expected = <AcpToolKind, String>{
        AcpToolKind.read: '2 reads',
        AcpToolKind.edit: '2 edits',
        AcpToolKind.delete: '2 deletes',
        AcpToolKind.move: '2 moves',
        AcpToolKind.search: '2 searches',
        AcpToolKind.execute: '2 commands',
        AcpToolKind.fetch: '2 fetches',
        AcpToolKind.think: '2 thoughts',
        AcpToolKind.switchMode: '2 mode switches',
        AcpToolKind.other: '2 tool calls',
      };
      for (final entry in expected.entries) {
        final summary = acpSummarizeToolCallGroup([
          makeEntry(id: '1', kind: entry.key),
          makeEntry(id: '2', kind: entry.key),
        ]);
        expect(summary.headline, entry.value);
      }
    });

    test('deduplicates short target paths and caps homogeneous detail', () {
      final summary = acpSummarizeToolCallGroup([
        makeEntry(
          id: '1',
          title: 'Read lib/a/foo.dart',
          kind: AcpToolKind.read,
          locations: const [AcpToolLocation(path: 'lib/a/foo.dart', line: 10)],
        ),
        makeEntry(
          id: '2',
          title: 'Read lib/a/foo.dart',
          kind: AcpToolKind.read,
          locations: const [AcpToolLocation(path: 'lib/a/foo.dart', line: 20)],
        ),
        makeEntry(
          id: '3',
          title: 'Read lib/b/bar.dart',
          kind: AcpToolKind.read,
          locations: const [AcpToolLocation(path: 'lib/b/bar.dart')],
        ),
        makeEntry(
          id: '4',
          title: 'Edit baz.dart',
          kind: AcpToolKind.read,
          diffs: const [AcpDiff(path: 'lib/c/baz.dart', unifiedDiff: '+x')],
        ),
      ]);
      expect(summary.headline, '4 reads');
      expect(summary.detail, 'foo.dart, bar.dart, +1');

      final runningSummary = acpSummarizeToolCallGroup([
        makeEntry(
          id: '1',
          title: 'Read lib/a/foo.dart',
          kind: AcpToolKind.read,
          locations: const [AcpToolLocation(path: 'lib/a/foo.dart')],
        ),
        makeEntry(
          id: '2',
          title: 'Read lib/b/bar.dart',
          kind: AcpToolKind.read,
          status: AcpToolStatus.running,
          locations: const [AcpToolLocation(path: 'lib/b/bar.dart')],
        ),
        makeEntry(
          id: '3',
          title: 'Read lib/a/foo.dart',
          kind: AcpToolKind.read,
          status: AcpToolStatus.pending,
          locations: const [AcpToolLocation(path: 'lib/a/foo.dart')],
        ),
      ]);
      expect(runningSummary.isRunning, isTrue);
      expect(runningSummary.isPending, isFalse);
      expect(runningSummary.isActive, isTrue);
      expect(runningSummary.activeCall?.id, '2');
      expect(runningSummary.additionalActiveCount, 1);
      expect(runningSummary.settledCount, 1);
      expect(
        runningSummary.semanticsLabel,
        '3 reads: foo.dart, bar.dart, 1 of 3 complete',
      );
    });

    test('formats mixed groups sorted by count, ties by enum index', () {
      final summary = acpSummarizeToolCallGroup([
        makeEntry(id: '1', kind: AcpToolKind.read),
        makeEntry(id: '2', kind: AcpToolKind.read),
        makeEntry(id: '3', kind: AcpToolKind.read),
        makeEntry(
          id: '4',
          kind: AcpToolKind.edit,
          diffs: const [
            AcpDiff(path: 'a.dart', unifiedDiff: '@@ -1,1 +1,2 @@\n-a\n+b\n+c'),
          ],
        ),
        makeEntry(
          id: '5',
          kind: AcpToolKind.edit,
          status: AcpToolStatus.failed,
          diffs: const [
            AcpDiff(path: 'b.dart', unifiedDiff: '@@ -1,1 +1,1 @@\n-x\n+y'),
          ],
        ),
        makeEntry(id: '6', kind: AcpToolKind.execute),
        makeEntry(id: '7', kind: AcpToolKind.search),
      ]);
      expect(summary.headline, '7 tools');
      expect(summary.detail, '3 read, 2 edit, 1 search, …');
      expect(summary.hasFailures, isTrue);
      expect(summary.totalAdditions, 3);
      expect(summary.totalDeletions, 2);
      expect(summary.diffTally, '+3 -2');
      expect(
        summary.semanticsLabel,
        '7 tools: 3 read, 2 edit, 1 search, …, 1 failed',
      );
    });

    test('tracks pending and cancelled status semantics', () {
      final pending = acpSummarizeToolCallGroup([
        makeEntry(
          id: '1',
          kind: AcpToolKind.execute,
          status: AcpToolStatus.pending,
        ),
        makeEntry(
          id: '2',
          kind: AcpToolKind.execute,
          status: AcpToolStatus.pending,
        ),
      ]);
      expect(pending.isRunning, isFalse);
      expect(pending.isPending, isTrue);
      expect(pending.isActive, isTrue);
      expect(pending.activeCall?.id, '1');
      expect(pending.additionalActiveCount, 1);
      expect(pending.semanticsLabel, '2 commands, 0 of 2 complete');

      final cancelled = acpSummarizeToolCallGroup([
        makeEntry(
          id: '1',
          kind: AcpToolKind.execute,
          status: AcpToolStatus.cancelled,
        ),
        makeEntry(
          id: '2',
          kind: AcpToolKind.execute,
          status: AcpToolStatus.cancelled,
        ),
      ]);
      expect(cancelled.allCancelled, isTrue);
      expect(cancelled.isActive, isFalse);
      expect(cancelled.activeCall, isNull);
      expect(cancelled.semanticsLabel, '2 commands, cancelled');
    });

    test(
      'extracts JSON rawInput subjects and deduplicates before truncating',
      () {
        expect(
          acpToolCallCompactTarget(
            makeCall(
              title: 'Run command',
              rawInput: '{\n  "command": "flutter test",\n  "cwd": "/repo"\n}',
            ),
          ),
          'flutter test',
        );
        expect(
          acpToolCallCompactTarget(
            makeCall(title: 'Run command', rawInput: '{\n  "unknown": 1\n}'),
          ),
          '"unknown": 1',
        );

        final longTarget = List.filled(120, 'a').join();
        expect(
          acpToolCallCompactTarget(
            makeCall(
              title: 'Run $longTarget',
              rawInput: 'command: $longTarget',
            ),
          ),
          isNull,
        );
      },
    );
  });
}
