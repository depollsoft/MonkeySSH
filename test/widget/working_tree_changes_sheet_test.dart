// ignore_for_file: public_member_api_docs

import 'dart:async';

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/domain/models/git_working_tree.dart';
import 'package:monkeyssh/domain/models/tmux_state.dart';
import 'package:monkeyssh/domain/services/git_working_tree_service.dart';
import 'package:monkeyssh/domain/services/ssh_exec_queue.dart';
import 'package:monkeyssh/presentation/widgets/acp_diff.dart';
import 'package:monkeyssh/presentation/widgets/working_tree_changes_sheet.dart';

import '../helpers/tooltip_finder.dart';
import '../support/fake_git_working_tree_service.dart';

final askAgent = findTooltip('Ask the agent about this hunk');

final refreshedAt = DateTime(2026, 10, 9, 14, 3, 7);

GitWorkingTreeSnapshot readySnapshot({
  List<GitChangedFile> files = const [],
  bool truncated = false,
  DateTime? at,
}) => GitWorkingTreeSnapshot(
  state: GitWorkingTreeState.ready,
  refreshedAt: at ?? refreshedAt,
  files: files,
  repositoryRoot: '/home/dev/monkeyssh',
  branch: 'feat/changes',
  truncated: truncated,
);

const modifiedFile = GitChangedFile(
  path: 'lib/main.dart',
  group: GitChangeGroup.unstaged,
  kind: GitChangeKind.modified,
  counts: GitLineCounts(added: 12, removed: 3),
);

const stagedRename = GitChangedFile(
  path: 'docs/guide.md',
  originalPath: 'docs/old guide.md',
  group: GitChangeGroup.staged,
  kind: GitChangeKind.renamed,
  counts: GitLineCounts(added: 0, removed: 0),
);

const untrackedFile = GitChangedFile(
  path: 'notes.txt',
  group: GitChangeGroup.untracked,
  kind: GitChangeKind.untracked,
);

const binaryFile = GitChangedFile(
  path: 'assets/logo.png',
  group: GitChangeGroup.unstaged,
  kind: GitChangeKind.modified,
  counts: GitLineCounts.binary(),
);

const conflictFile = GitChangedFile(
  path: 'pubspec.lock',
  group: GitChangeGroup.conflicted,
  kind: GitChangeKind.conflicted,
  statusCode: 'UU',
);

GitFileDiff twoHunkDiff({bool truncated = false}) => GitFileDiff(
  headerLines: const [
    'diff --git a/lib/main.dart b/lib/main.dart',
    'index 1..2 100644',
    '--- a/lib/main.dart',
    '+++ b/lib/main.dart',
  ],
  hunks: [
    GitDiffHunk(
      header: '@@ -1,3 +1,4 @@ void main()',
      lines: const [' a', '-b', '+B', ' c', '+d'],
      oldStart: 1,
      oldCount: 3,
      newStart: 1,
      newCount: 4,
    ),
    GitDiffHunk(
      header: '@@ -40,2 +41,3 @@',
      lines: const [' x', '+y', ' z'],
      oldStart: 40,
      oldCount: 2,
      newStart: 41,
      newCount: 3,
    ),
  ],
  binary: false,
  truncated: truncated,
);

/// A host whose git answers when the test says so, behind the real service.
class _GitHost {
  final memory = GitStatusMemory();

  /// The commands run so far: `status`, `counts` or `diff`.
  final asked = <String>[];
  final _unanswered = <(String, Completer<GitCommandOutput>)>[];
  int stops = 0;

  /// The service for one opening of the sheet.
  GitWorkingTreeService open() => GitWorkingTreeService(
    (script, {required maxBytes, required timeout}) {
      final command = script.contains('--porcelain')
          ? 'status'
          : script.contains('--numstat')
          ? 'counts'
          : 'diff';
      asked.add(command);
      final answer = Completer<GitCommandOutput>();
      _unanswered.add((command, answer));
      return answer.future;
    },
    stopBackgroundRuns: () => stops++,
    memory: memory,
    markerFactory: () => 'M',
    clock: () => refreshedAt,
  );

  Completer<GitCommandOutput> _oldest(String command) {
    final index = _unanswered.indexWhere((entry) => entry.$1 == command);
    return _unanswered.removeAt(index).$2;
  }

  void answer(String command, String stdout) =>
      _oldest(command)
          .complete(GitCommandOutput(stdout: stdout, truncated: false));

  void fail(String command, Object error) =>
      _oldest(command).completeError(error);

  /// Answers a status with unstaged changes to [paths], the new files
  /// [untracked], and changes against [base] to [basePaths] when there is one.
  void answerStatus(
    List<String> paths, {
    String root = '/r',
    String? base,
    List<String> basePaths = const [],
    List<String> untracked = const [],
  }) => answer(
    'status',
    [
      'M:root\n$root\nM:status\n',
      for (final path in paths)
        '1 .M N... 100644 100644 100644 a a $path\u0000',
      for (final path in untracked) '? $path\u0000',
      '\nM:status-exit:0\n',
      if (base != null) ...[
        'M:base-ref\n$base\nM:base-oid\n${'0' * 40}\nM:base-raw\n',
        for (final path in basePaths) ':100644 100644 a b M\u0000$path\u0000',
        '\nM:base-raw-exit:0\n',
      ],
    ].join(),
  );

  /// Answers the counts of the files in [group] with [added] lines each.
  void answerCounts(Map<String, int> added, {String group = 'unstaged'}) =>
      answer(
        'counts',
        [
          '\nM:$group\n',
          for (final MapEntry(:key, :value) in added.entries)
            '$value\t0\t$key\u0000',
          '\nM:$group-end\n',
        ].join(),
      );
}

/// Shows the sheet's contents as they are the moment a sheet opens; [key]
/// tells one opening from the next.
Future<void> _openContents(
  WidgetTester tester,
  _GitHost host, {
  required int key,
  List<String> directories = const ['/r'],
}) async {
  final controller = ScrollController();
  addTearDown(controller.dispose);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: WorkingTreeChangesSheet(
          key: ValueKey(key),
          service: host.open(),
          directory: directories.first,
          directories: directories,
          scrollController: controller,
          canAskAgent: true,
        ),
      ),
    ),
  );
}

/// Hosts the sheet behind a button so tests can read the popped prompt.
class _Host extends StatefulWidget {
  const _Host({
    required this.service,
    required this.directory,
    this.directories = const <String>[],
    this.unavailableMessage,
    this.canAskAgent = true,
  });

  final GitWorkingTreeService? service;
  final String? directory;
  final List<String> directories;
  final String? unavailableMessage;
  final bool canAskAgent;

  @override
  State<_Host> createState() => _HostState();
}

class _HostState extends State<_Host> {
  String? prompt;
  bool closed = false;

  @override
  Widget build(BuildContext context) => Scaffold(
    body: Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextButton(
            onPressed: () async {
              final result = await showWorkingTreeChangesSheet(
                context: context,
                service: widget.service,
                directory: widget.directory,
                directories: widget.directories,
                unavailableMessage: widget.unavailableMessage,
                canAskAgent: widget.canAskAgent,
              );
              setState(() {
                prompt = result;
                closed = true;
              });
            },
            child: const Text('open'),
          ),
          if (closed) Text('prompt: ${prompt ?? 'none'}'),
        ],
      ),
    ),
  );
}

Future<_HostState> _pumpSheet(
  WidgetTester tester, {
  required GitWorkingTreeService? service,
  String? directory = '/home/dev/monkeyssh/lib',
  List<String> directories = const <String>[],
  String? unavailableMessage,
  bool canAskAgent = true,
  Size size = const Size(390, 844),
}) async {
  tester.view.physicalSize = size * 3;
  tester.view.devicePixelRatio = 3;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MaterialApp(
      home: MediaQuery(
        data: MediaQueryData(size: size, disableAnimations: true),
        child: _Host(
          service: service,
          directory: directory,
          directories: directories,
          unavailableMessage: unavailableMessage,
          canAskAgent: canAskAgent,
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
  return tester.state<_HostState>(find.byType(_Host));
}

void main() {
  test('formats the refresh time in 12- and 24-hour clocks', () {
    expect(
      formatWorkingTreeRefreshTime(refreshedAt, use24HourFormat: true),
      '14:03:07',
    );
    expect(
      formatWorkingTreeRefreshTime(refreshedAt, use24HourFormat: false),
      '2:03:07 PM',
    );
    expect(
      formatWorkingTreeRefreshTime(
        DateTime(2026, 1, 1, 0, 5, 9),
        use24HourFormat: false,
      ),
      '12:05:09 AM',
    );
  });

  testWidgets('lists changes by group with counts and refresh time', (
    tester,
  ) async {
    final service = FakeGitWorkingTreeService(
      snapshots: [
        readySnapshot(
          files: [
            conflictFile,
            stagedRename,
            binaryFile,
            modifiedFile,
            untrackedFile,
          ],
        ),
      ],
      untrackedCounts: {'notes.txt': const GitLineCounts(added: 7, removed: 0)},
    );
    await _pumpSheet(tester, service: service);

    expect(service.statusDirectories, ['/home/dev/monkeyssh/lib']);
    expect(find.text('Working tree changes'), findsOneWidget);
    expect(find.text('monkeyssh · feat/changes'), findsOneWidget);
    expect(find.text('refreshed 2:03:07 PM'), findsOneWidget);
    expect(find.text('conflicts · 1'), findsOneWidget);
    expect(find.text('staged · 1'), findsOneWidget);
    expect(find.text('unstaged · 2'), findsOneWidget);
    expect(find.text('untracked · 1'), findsOneWidget);
    expect(find.text('guide.md'), findsOneWidget);
    expect(find.text('from docs/old guide.md'), findsOneWidget);
    expect(find.text('bin'), findsOneWidget);
    expect(find.text('+12 −3'), findsOneWidget);
    // Untracked counts arrive after the list, without a zero side.
    expect(find.text('+7'), findsOneWidget);
    // A rename with no edits shows no counts at all.
    expect(find.textContaining('+0'), findsNothing);
    expect(
      find.bySemanticsLabel(
        'lib/main.dart, unstaged, modified, 12 added, 3 removed',
      ),
      findsOneWidget,
    );
    expect(
      find.bySemanticsLabel('notes.txt, untracked, 7 added'),
      findsOneWidget,
    );
    expect(find.bySemanticsLabel('pubspec.lock, conflict UU'), findsOneWidget);
  });

  testWidgets('opens a file into hunks and asks the agent about one', (
    tester,
  ) async {
    final service = FakeGitWorkingTreeService(
      snapshots: [
        readySnapshot(files: [modifiedFile]),
      ],
      diffs: {'lib/main.dart': twoHunkDiff()},
    );
    final host = await _pumpSheet(tester, service: service);

    await tester.tap(find.text('main.dart'));
    await tester.pumpAndSettle();

    expect(service.diffRequests, ['unstaged:lib/main.dart']);
    expect(find.text('unstaged · lib'), findsOneWidget);
    expect(find.byType(AcpDiffView), findsNWidgets(2));
    expect(find.text('@@ -1,3 +1,4 @@ void main()'), findsOneWidget);
    expect(find.text('+B'), findsOneWidget);
    // Lines 5-40 of the new file are collapsed between the hunks.
    expect(find.text('36 unchanged lines'), findsOneWidget);
    // The redundant diff/index/---/+++ lines are not repeated.
    expect(find.text('index 1..2 100644'), findsNothing);

    // A phone-width sheet keeps the hunk header's room: the action is an
    // icon with a tooltip.
    expect(find.text('Ask agent'), findsNothing);
    await tester.tap(askAgent.first);
    await tester.pumpAndSettle();

    expect(find.byType(WorkingTreeChangesSheet), findsNothing);
    expect(
      host.prompt,
      'About this hunk in lib/main.dart (an unstaged change in the working '
      'tree):\n\n```diff\n@@ -1,3 +1,4 @@ void main()\n a\n-b\n+B\n c\n+d\n'
      '```\n\n',
    );
  });

  testWidgets('back returns from a diff to the file list', (tester) async {
    final service = FakeGitWorkingTreeService(
      snapshots: [
        readySnapshot(files: [modifiedFile]),
      ],
      diffs: {'lib/main.dart': twoHunkDiff(truncated: true)},
    );
    await _pumpSheet(tester, service: service);
    await tester.tap(find.text('main.dart'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Diff cut off at 512 KB'), findsOneWidget);

    await tester.tap(findTooltip('Back to changed files'));
    await tester.pumpAndSettle();
    expect(find.text('Working tree changes'), findsOneWidget);
    expect(find.text('unstaged · 1'), findsOneWidget);

    // System back also leaves the diff before closing the sheet.
    await tester.tap(find.text('main.dart'));
    await tester.pumpAndSettle();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('unstaged · 1'), findsOneWidget);
  });

  testWidgets('hides Ask agent when there is nowhere to send it', (
    tester,
  ) async {
    final service = FakeGitWorkingTreeService(
      snapshots: [
        readySnapshot(files: [modifiedFile]),
      ],
      diffs: {'lib/main.dart': twoHunkDiff()},
    );
    await _pumpSheet(tester, service: service, canAskAgent: false);
    await tester.tap(find.text('main.dart'));
    await tester.pumpAndSettle();
    expect(find.byType(AcpDiffView), findsNWidgets(2));
    expect(askAgent, findsNothing);
  });

  testWidgets('a wide sheet labels Ask agent', (tester) async {
    final service = FakeGitWorkingTreeService(
      snapshots: [
        readySnapshot(files: [modifiedFile]),
      ],
      diffs: {'lib/main.dart': twoHunkDiff()},
    );
    await _pumpSheet(tester, service: service, size: const Size(1024, 1366));
    await tester.tap(find.text('main.dart'));
    await tester.pumpAndSettle();
    expect(find.text('Ask agent'), findsNWidgets(2));
  });

  testWidgets('says the last hunk of a cut-off diff may be incomplete', (
    tester,
  ) async {
    final service = FakeGitWorkingTreeService(
      snapshots: [
        readySnapshot(files: [modifiedFile]),
      ],
      diffs: {'lib/main.dart': twoHunkDiff(truncated: true)},
    );
    var host = await _pumpSheet(tester, service: service);
    await tester.tap(find.text('main.dart'));
    await tester.pumpAndSettle();
    await tester.tap(askAgent.last);
    await tester.pumpAndSettle();
    expect(host.prompt, contains('@@ -40,2 +41,3 @@'));
    expect(host.prompt, contains('so this hunk may be incomplete'));

    // Earlier hunks ended before the cap.
    host = await _pumpSheet(tester, service: service);
    await tester.tap(find.text('main.dart'));
    await tester.pumpAndSettle();
    await tester.tap(askAgent.first);
    await tester.pumpAndSettle();
    expect(host.prompt, contains('@@ -1,3 +1,4 @@'));
    expect(host.prompt, isNot(contains('may be incomplete')));
  });

  testWidgets('Ask agent waits while a refresh rereads the diff', (
    tester,
  ) async {
    final service = FakeGitWorkingTreeService(
      snapshots: [
        readySnapshot(files: [modifiedFile]),
      ],
      diffs: {'lib/main.dart': twoHunkDiff()},
    );
    await _pumpSheet(tester, service: service);
    await tester.tap(find.text('main.dart'));
    await tester.pumpAndSettle();

    bool enabled(Finder button) =>
        tester
            .widget<IconButton>(
              find.ancestor(of: button, matching: find.byType(IconButton)),
            )
            .onPressed !=
        null;
    expect(enabled(askAgent.first), isTrue);

    final gate = service.diffGate = Completer<void>();
    await tester.tap(findTooltip('Refresh'));
    await tester.pump();
    await tester.pump();
    // The old diff stays readable but cannot be quoted as current.
    expect(find.text('+B'), findsOneWidget);
    expect(enabled(askAgent.first), isFalse);

    gate.complete();
    await tester.pumpAndSettle();
    expect(enabled(askAgent.first), isTrue);
  });

  testWidgets('names a repository rooted at /', (tester) async {
    final service = FakeGitWorkingTreeService(
      snapshots: [
        GitWorkingTreeSnapshot(
          state: GitWorkingTreeState.ready,
          refreshedAt: refreshedAt,
          files: const [modifiedFile],
          repositoryRoot: '/',
          branch: 'main',
        ),
      ],
    );
    await _pumpSheet(tester, service: service, directory: '/');
    expect(find.text('/ · main'), findsOneWidget);
  });

  testWidgets('the title and subtitle wrap rather than truncate', (
    tester,
  ) async {
    final service = FakeGitWorkingTreeService(
      snapshots: [
        readySnapshot(files: [modifiedFile]),
      ],
    );
    // The test font's square glyphs are about as wide as JetBrains Mono at
    // 1.7x text, so neither line fits on one row of a phone-width sheet.
    await _pumpSheet(tester, service: service);
    for (final text in ['Working tree changes', 'monkeyssh · feat/changes']) {
      final paragraph = tester.renderObject<RenderParagraph>(find.text(text));
      expect(paragraph.didExceedMaxLines, isFalse, reason: text);
    }
  });

  testWidgets('binary and rename-only files explain the missing diff', (
    tester,
  ) async {
    final service = FakeGitWorkingTreeService(
      snapshots: [
        readySnapshot(files: [stagedRename, binaryFile]),
      ],
      diffs: {
        'assets/logo.png': GitFileDiff(
          headerLines: const ['Binary files a/x and b/x differ'],
          hunks: const [],
          binary: true,
          truncated: false,
        ),
        'docs/guide.md': GitFileDiff(
          headerLines: const [
            'diff --git a/docs/old guide.md b/docs/guide.md',
            'similarity index 100%',
            'rename from docs/old guide.md',
            'rename to docs/guide.md',
          ],
          hunks: const [],
          binary: false,
          truncated: false,
        ),
      },
    );
    await _pumpSheet(tester, service: service);

    await tester.tap(find.text('logo.png'));
    await tester.pumpAndSettle();
    expect(find.text('binary file'), findsOneWidget);

    await tester.tap(findTooltip('Back to changed files'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('guide.md'));
    await tester.pumpAndSettle();
    expect(find.text('rename from docs/old guide.md'), findsOneWidget);
    expect(
      find.text('No text changes beyond the lines above.'),
      findsOneWidget,
    );
  });

  for (final (state, title) in [
    (GitWorkingTreeState.notRepository, 'not a git repository'),
    (GitWorkingTreeState.missingDirectory, 'directory not found'),
    (GitWorkingTreeState.gitUnavailable, 'git not found'),
    (GitWorkingTreeState.unsafeRepository, 'repository not trusted'),
    (GitWorkingTreeState.failed, 'git status failed'),
  ]) {
    testWidgets('shows a clear state for $state', (tester) async {
      final service = FakeGitWorkingTreeService(
        snapshots: [
          GitWorkingTreeSnapshot(state: state, refreshedAt: refreshedAt),
        ],
      );
      await _pumpSheet(tester, service: service);
      expect(find.text(title), findsOneWidget);
    });
  }

  testWidgets('names the git version a failed status may need', (tester) async {
    final service = FakeGitWorkingTreeService(
      snapshots: [
        GitWorkingTreeSnapshot(
          state: GitWorkingTreeState.failed,
          refreshedAt: refreshedAt,
          exitCode: 129,
        ),
        GitWorkingTreeSnapshot(
          state: GitWorkingTreeState.failed,
          refreshedAt: refreshedAt,
          exitCode: 128,
        ),
      ],
    );
    await _pumpSheet(tester, service: service);
    expect(find.textContaining('need git 2.11 or newer'), findsOneWidget);

    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(find.text('git exited with status 128.'), findsOneWidget);
  });

  testWidgets('warns when the list was cut off', (tester) async {
    final service = FakeGitWorkingTreeService(
      snapshots: [
        readySnapshot(files: [modifiedFile], truncated: true),
      ],
    );
    await _pumpSheet(tester, service: service);
    expect(find.textContaining('Too many changes'), findsOneWidget);
  });

  testWidgets('a failed read offers retry, and refresh rereads', (
    tester,
  ) async {
    final service = FakeGitWorkingTreeService(
      snapshots: [
        const GitWorkingTreeTimeoutException(),
        readySnapshot(files: [modifiedFile]),
        readySnapshot(
          files: [modifiedFile, untrackedFile],
          at: DateTime(2026, 10, 9, 14, 5),
        ),
      ],
    );
    await _pumpSheet(tester, service: service);
    expect(find.text("couldn't read git status"), findsOneWidget);
    expect(find.textContaining('took too long'), findsOneWidget);

    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(find.text('unstaged · 1'), findsOneWidget);

    await tester.tap(findTooltip('Refresh'));
    await tester.pumpAndSettle();
    expect(find.text('untracked · 1'), findsOneWidget);
    expect(find.text('refreshed 2:05:00 PM'), findsOneWidget);
    expect(service.statusDirectories, hasLength(3));
  });

  testWidgets('a failed refresh keeps the last result and says so', (
    tester,
  ) async {
    final service = FakeGitWorkingTreeService(
      snapshots: [
        readySnapshot(files: [modifiedFile]),
        const GitWorkingTreeTimeoutException(),
      ],
      diffs: {'lib/main.dart': twoHunkDiff()},
    );
    await _pumpSheet(tester, service: service);

    await tester.tap(findTooltip('Refresh'));
    await tester.pumpAndSettle();
    expect(find.text('unstaged · 1'), findsOneWidget);
    expect(find.text('Refresh failed'), findsOneWidget);
    expect(
      find.textContaining('Showing results from 2:03:07 PM'),
      findsOneWidget,
    );

    // The warning follows the user into a file's diff.
    await tester.tap(find.text('main.dart'));
    await tester.pumpAndSettle();
    expect(find.text('Refresh failed'), findsOneWidget);
    expect(find.byType(AcpDiffView), findsNWidgets(2));
  });

  testWidgets('a failed refresh fits a small phone at large text sizes', (
    tester,
  ) async {
    final service = FakeGitWorkingTreeService(
      snapshots: [
        readySnapshot(files: [modifiedFile, stagedRename, untrackedFile]),
        const GitWorkingTreeTimeoutException(),
      ],
      diffs: {'lib/main.dart': twoHunkDiff()},
    );
    tester.view.physicalSize = const Size(320, 568) * 2;
    tester.view.devicePixelRatio = 2;
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpWidget(
      MaterialApp(
        home: _Host(service: service, directory: '/srv/project'),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.tap(findTooltip('Refresh'));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.text('Refresh failed'), findsOneWidget);
    // The retained list is still reachable below the banner.
    await tester.scrollUntilVisible(
      find.text('notes.txt'),
      200,
      scrollable: find.byType(Scrollable).last,
    );
    expect(find.text('notes.txt'), findsOneWidget);

    await tester.tap(find.text('main.dart'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('Refresh failed'), findsOneWidget);
  });

  testWidgets('a failed refresh of a clean tree does not claim it is clean', (
    tester,
  ) async {
    final service = FakeGitWorkingTreeService(
      snapshots: [readySnapshot(), const GitWorkingTreeTimeoutException()],
    );
    await _pumpSheet(tester, service: service);
    expect(find.text('nothing to commit'), findsOneWidget);

    await tester.tap(findTooltip('Refresh'));
    await tester.pumpAndSettle();
    expect(find.text('Refresh failed'), findsOneWidget);
    await tester.tap(find.widgetWithText(TextButton, 'Retry'));
    await tester.pumpAndSettle();
    expect(service.statusDirectories, hasLength(3));
  });

  testWidgets('keeps leading and trailing spaces in the directory', (
    tester,
  ) async {
    final service = FakeGitWorkingTreeService(snapshots: [readySnapshot()]);
    await _pumpSheet(tester, service: service, directory: ' /srv/project ');
    expect(service.statusDirectories, [' /srv/project ']);
  });

  testWidgets('an untracked directory explains why it has no diff', (
    tester,
  ) async {
    final service = FakeGitWorkingTreeService(
      snapshots: [
        readySnapshot(
          files: const [
            GitChangedFile(
              path: 'vendor/plugin/',
              group: GitChangeGroup.untracked,
              kind: GitChangeKind.untracked,
            ),
          ],
        ),
      ],
    );
    await _pumpSheet(tester, service: service);
    // The slash marks it as a directory before it is opened.
    await tester.tap(find.text('plugin/'));
    await tester.pumpAndSettle();
    expect(find.text('untracked directory'), findsOneWidget);
    expect(service.diffRequests, isEmpty);
  });

  testWidgets('without a directory or connection it explains why', (
    tester,
  ) async {
    final service = FakeGitWorkingTreeService(snapshots: [readySnapshot()]);
    await _pumpSheet(tester, service: service, directory: null);
    expect(find.text('no working directory'), findsOneWidget);
    expect(service.statusDirectories, isEmpty);
    expect(findTooltip('Refresh'), findsNothing);

    await tester.tap(findTooltip('Close'));
    await tester.pumpAndSettle();
    expect(find.text('prompt: none'), findsOneWidget);

    await _pumpSheet(
      tester,
      service: null,
      unavailableMessage: 'Connect to the host to read its working tree.',
    );
    expect(find.text('changes unavailable'), findsOneWidget);
    expect(
      find.text('Connect to the host to read its working tree.'),
      findsOneWidget,
    );
  });

  testWidgets('fits a small phone in light and dark themes', (tester) async {
    for (final theme in [ThemeData.light(), ThemeData.dark()]) {
      final service = FakeGitWorkingTreeService(
        snapshots: [
          readySnapshot(
            files: [
              const GitChangedFile(
                path:
                    'packages/a/very/deeply/nested/directory/with_a_long_'
                    'file_name_that_needs_ellipsis.dart',
                group: GitChangeGroup.unstaged,
                kind: GitChangeKind.modified,
                counts: GitLineCounts(added: 12345, removed: 6789),
              ),
            ],
          ),
        ],
        diffs: {
          'packages/a/very/deeply/nested/directory/with_a_long_file_name_'
                  'that_needs_ellipsis.dart':
              twoHunkDiff(),
        },
      );
      tester.view.physicalSize = const Size(320, 568) * 2;
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          home: _Host(service: service, directory: '/srv'),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.tap(find.byType(InkWell).last);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(askAgent, findsNWidgets(2));
      final askSize = tester.getSize(
        find.ancestor(of: askAgent.first, matching: find.byType(IconButton)),
      );
      expect(askSize.height, greaterThanOrEqualTo(44));
      expect(askSize.width, greaterThanOrEqualTo(44));
      await tester.pumpWidget(const SizedBox.shrink());
    }
  });

  group('while the host is still answering', () {
    Finder refreshing() => find.bySemanticsLabel('Refreshing');
    Finder counting() => find.descendant(
      of: findTooltip('Refresh'),
      matching: find.byType(CircularProgressIndicator),
    );

    testWidgets('files show before their counts, which move nothing', (
      tester,
    ) async {
      final host = _GitHost();
      final paths = [for (var i = 10; i < 70; i++) 'src/f$i.txt'];
      await _openContents(tester, host, key: 1);
      host.answerStatus(paths);
      await tester.pump();

      expect(find.text('unstaged · 60'), findsOneWidget);
      expect(find.textContaining('+'), findsNothing);
      expect(
        find.bySemanticsLabel('src/f10.txt, unstaged, modified'),
        findsOneWidget,
      );
      expect(counting(), findsOneWidget);

      await tester.drag(find.text('f15.txt'), const Offset(0, -400));
      await tester.pump();
      final rows = find.descendant(
        of: find.byType(ListView),
        matching: find.byType(InkWell),
      );
      final before = [
        for (final row in rows.evaluate())
          tester.getRect(find.byWidget(row.widget)),
      ];
      host.answerCounts({for (final path in paths) path: 7});
      await tester.pump();

      expect(find.text('+7'), findsWidgets);
      expect(counting(), findsNothing);
      expect([
        for (final row in rows.evaluate())
          tester.getRect(find.byWidget(row.widget)),
      ], before);
      expect(host.asked, ['status', 'counts']);
    });

    for (final (name, error) in [
      ('fail', StateError('no channel')),
      ('time out', TimeoutException('slow')),
    ]) {
      testWidgets('the list stays when the counts $name', (tester) async {
        final host = _GitHost();
        await _openContents(tester, host, key: 1);
        host.answerStatus(['a.txt']);
        await tester.pump();
        host.answerCounts({'a.txt': 7});
        await tester.pump();

        await tester.tap(findTooltip('Refresh'));
        await tester.pump();
        host.answerStatus(['a.txt', 'b.txt']);
        await tester.pump();
        // The last count stays while the new one is read, and no longer.
        expect(find.text('+7'), findsOneWidget);
        expect(counting(), findsOneWidget);
        host.fail('counts', error);
        await tester.pump();

        expect(find.text('a.txt'), findsOneWidget);
        expect(find.text('b.txt'), findsOneWidget);
        expect(find.text('+7'), findsNothing);
        expect(find.text('Refresh failed'), findsNothing);
        expect(counting(), findsNothing);
      });
    }

    testWidgets('the last list shows at once when reopened, marked as old', (
      tester,
    ) async {
      final host = _GitHost();
      await _openContents(tester, host, key: 1);
      host.answerStatus(['a.txt', 'gone.txt']);
      await tester.pump();
      host.answerCounts({'a.txt': 7});
      await tester.pump();

      await _openContents(tester, host, key: 2);
      // No pump since: this is the first frame.
      expect(find.text('a.txt'), findsOneWidget);
      expect(find.text('gone.txt'), findsOneWidget);
      expect(find.textContaining('+'), findsNothing);
      expect(refreshing(), findsOneWidget);
      expect(findTooltip('Refresh'), findsNothing);

      host.answerStatus(['a.txt', 'new.txt']);
      await tester.pump();
      expect(find.text('gone.txt'), findsNothing);
      expect(find.text('new.txt'), findsOneWidget);
    });

    testWidgets('a file that is gone from the old list offers nothing', (
      tester,
    ) async {
      final host = _GitHost();
      await _openContents(tester, host, key: 1);
      host.answerStatus(['a.txt', 'gone.txt']);
      await tester.pump();

      await _openContents(tester, host, key: 2);
      await tester.tap(find.text('gone.txt'));
      await tester.pump();
      // What it shows is read now, not taken from the old list.
      expect(host.asked.last, 'diff');
      host.answer('diff', 'M:diff\n\nM:exit:0\n');
      await tester.pump();
      expect(find.text('No text changes in this file.'), findsOneWidget);
      expect(askAgent, findsNothing);

      host.answerStatus(['a.txt']);
      await tester.pump();
      expect(find.text('No text changes in this file.'), findsNothing);
      expect(find.text('gone.txt'), findsNothing);
      expect(find.text('a.txt'), findsOneWidget);
    });

    testWidgets('nothing is asked about a hunk while the list is old', (
      tester,
    ) async {
      final host = _GitHost();
      await _openContents(tester, host, key: 1);
      host.answerStatus(['a.txt']);
      await tester.pump();

      await _openContents(tester, host, key: 2);
      await tester.tap(find.text('a.txt'));
      await tester.pump();
      const diff = 'M:diff\n@@ -1 +1 @@\n-a\n+b\n\nM:exit:0\n';
      host.answer('diff', diff);
      await tester.pump();
      VoidCallback? ask() => tester
          .widget<ButtonStyleButton>(
            find.ancestor(
              of: find.text('Ask agent'),
              matching: find.byWidgetPredicate((w) => w is ButtonStyleButton),
            ),
          )
          .onPressed;
      expect(ask(), isNull);
      host.fail('status', TimeoutException('slow'));
      await tester.pump();
      expect(find.text('Refresh failed'), findsOneWidget);
      expect(ask(), isNull);
      await tester.tap(findTooltip('Refresh'));
      await tester.pump();
      host.answerStatus(['a.txt']);
      await tester.pump();
      host.answer('diff', diff);
      await tester.pump();
      expect(ask(), isNotNull);
    });

    testWidgets('each scope reads its own counts, once it shows', (
      tester,
    ) async {
      final host = _GitHost();
      await _openContents(tester, host, key: 1);
      host.answerStatus(['a.txt'], base: 'main', basePaths: ['a.txt', 'b.txt']);
      await tester.pump();
      expect(find.text('a.txt'), findsOneWidget);
      expect(find.text('b.txt'), findsOneWidget);
      expect(find.textContaining('+'), findsNothing);
      expect(counting(), findsOneWidget);
      host.answerCounts({'a.txt': 7, 'b.txt': 8}, group: 'branch');
      await tester.pump();
      expect(find.text('+7'), findsOneWidget);
      expect(find.text('+8'), findsOneWidget);
      expect(host.asked, ['status', 'counts']);

      await tester.tap(find.text('Uncommitted'));
      await tester.pump();
      expect(find.text('a.txt'), findsOneWidget);
      expect(find.text('b.txt'), findsNothing);
      expect(find.textContaining('+'), findsNothing);
      expect(counting(), findsOneWidget);
      host.fail('counts', TimeoutException('slow'));
      await tester.pump();
      expect(find.text('a.txt'), findsOneWidget);
      expect(find.textContaining('+'), findsNothing);
      expect(counting(), findsNothing);

      // The other scope keeps its counts, and neither reads them again.
      await tester.tap(find.text('vs main'));
      await tester.pump();
      expect(find.text('+7'), findsOneWidget);
      await tester.tap(find.text('Uncommitted'));
      await tester.pump();
      expect(host.asked, ['status', 'counts', 'counts']);
    });

    testWidgets('the list can be refreshed while lines are counted', (
      tester,
    ) async {
      final host = _GitHost();
      await _openContents(tester, host, key: 1);
      host.answerStatus(['a.txt']);
      await tester.pump();
      expect(counting(), findsOneWidget);

      host.stops = 0;
      await tester.tap(findTooltip('Refresh'));
      await tester.pump();
      expect(host.stops, 1);
      expect(refreshing(), findsOneWidget);
      host.answerStatus(['a.txt', 'b.txt']);
      await tester.pump();
      expect(find.text('b.txt'), findsOneWidget);
      expect(host.asked, ['status', 'counts', 'status', 'counts']);
    });

    testWidgets('changing scope puts the counts now on screen first', (
      tester,
    ) async {
      final host = _GitHost();
      await _openContents(tester, host, key: 1);
      host.answerStatus(
        ['a.txt'],
        untracked: ['new.txt'],
        base: 'main',
        basePaths: ['b.txt'],
      );
      await tester.pump();
      // The branch's files, then the untracked ones.
      expect(host.asked, ['status', 'counts', 'counts']);

      host.stops = 0;
      await tester.tap(find.text('Uncommitted'));
      await tester.pump();
      expect(host.stops, 1);
      expect(counting(), findsOneWidget);
      expect(host.asked, hasLength(5));
      // Both reads were stopped, and what they still say is not used.
      host
        ..answerCounts({'b.txt': 8}, group: 'branch')
        ..fail('counts', const SshExecStoppedException());
      await tester.pump();
      expect(counting(), findsOneWidget);
      host
        ..answerCounts({'a.txt': 7})
        ..answer(
          'counts',
          'M:counts\n2\t0\t\u0000/dev/null\u0000./new.txt\u0000\nM:end\n',
        );
      await tester.pump();
      expect(find.text('+7'), findsOneWidget);
      expect(find.text('+2'), findsOneWidget);
      expect(counting(), findsNothing);

      // The counts that were stopped are read when their files show again.
      await tester.tap(find.text('vs main'));
      await tester.pump();
      expect(find.text('+2'), findsOneWidget);
      expect(find.text('+8'), findsNothing);
      expect(host.asked, hasLength(6));
      host.answerCounts({'b.txt': 8}, group: 'branch');
      await tester.pump();
      expect(find.text('+8'), findsOneWidget);
    });

    testWidgets("a scope's failed counts leave the other's to be read", (
      tester,
    ) async {
      final host = _GitHost();
      await _openContents(tester, host, key: 1);
      host.answerStatus(['a.txt'], base: 'main', basePaths: ['b.txt']);
      await tester.pump();
      host.fail('counts', TimeoutException('slow'));
      await tester.pump();
      expect(find.text('b.txt'), findsOneWidget);
      expect(find.textContaining('+'), findsNothing);

      await tester.tap(find.text('Uncommitted'));
      await tester.pump();
      host.answerCounts({'a.txt': 7});
      await tester.pump();
      expect(find.text('+7'), findsOneWidget);
    });

    testWidgets(
      "another base branch takes over none of the last one's counts",
      (tester) async {
        final host = _GitHost();
        await _openContents(tester, host, key: 1);
        host.answerStatus([], base: 'main', basePaths: ['a.txt']);
        await tester.pump();
        host.answerCounts({'a.txt': 7}, group: 'branch');
        await tester.pump();

        await tester.tap(findTooltip('Refresh'));
        await tester.pump();
        host.answerStatus([], base: 'main', basePaths: ['a.txt']);
        await tester.pump();
        expect(find.text('+7'), findsOneWidget);
        host.answerCounts({'a.txt': 7}, group: 'branch');
        await tester.pump();

        await tester.tap(findTooltip('Refresh'));
        await tester.pump();
        host.answerStatus([], base: 'release', basePaths: ['a.txt']);
        await tester.pump();
        expect(find.text('a.txt'), findsOneWidget);
        expect(find.text('+7'), findsNothing);
      },
    );

    testWidgets('another repository in the directory takes over nothing', (
      tester,
    ) async {
      final host = _GitHost();
      await _openContents(tester, host, key: 1);
      host.answerStatus(['a.txt']);
      await tester.pump();
      host.answerCounts({'a.txt': 7});
      await tester.pump();

      await _openContents(tester, host, key: 2);
      await tester.tap(find.text('a.txt'));
      await tester.pump();
      host.answerStatus(['a.txt'], root: '/r/nested');
      await tester.pump();
      // Back in the list: the open file was the other repository's.
      expect(find.text('unstaged · 1'), findsOneWidget);
      expect(find.text('+7'), findsNothing);
      // Nobody waits for that file any more.
      expect(refreshing(), findsNothing);
    });

    testWidgets('each directory shows its own last list', (tester) async {
      final host = _GitHost();
      const directories = ['/r/one', '/r/two', '/r/three'];
      await _openContents(tester, host, key: 1, directories: directories);
      host.answerStatus(['one.txt'], root: '/r/one');
      await tester.pump();
      await tester.tap(find.widgetWithText(ChoiceChip, 'two'));
      await tester.pump();
      expect(find.text('one.txt'), findsNothing);
      host.answerStatus(['two.txt'], root: '/r/two');
      await tester.pump();
      expect(find.text('two.txt'), findsOneWidget);

      await tester.tap(find.widgetWithText(ChoiceChip, 'one'));
      await tester.pump();
      expect(find.text('one.txt'), findsOneWidget);
      expect(find.text('two.txt'), findsNothing);
      await tester.tap(find.widgetWithText(ChoiceChip, 'three'));
      await tester.pump();
      expect(find.text('one.txt'), findsNothing);
      expect(find.text('two.txt'), findsNothing);
    });

    testWidgets('reopening shares the read, and closing stops the counts', (
      tester,
    ) async {
      final host = _GitHost();
      await _openContents(tester, host, key: 1);
      await _openContents(tester, host, key: 2);
      expect(host.asked, ['status']);
      host.answerStatus(['a.txt']);
      await tester.pump();
      expect(find.text('a.txt'), findsOneWidget);
      // Only the sheet still open asks for the counts.
      expect(host.asked, ['status', 'counts']);

      host.stops = 0;
      await tester.pumpWidget(const SizedBox());
      expect(host.stops, 1);
    });

    testWidgets('changing directory stops the counts', (tester) async {
      final host = _GitHost();
      await _openContents(
        tester,
        host,
        key: 1,
        directories: const ['/r/one', '/r/two'],
      );
      host.answerStatus(['a.txt', 'one.txt']);
      await tester.pump();
      host.stops = 0;
      await tester.tap(find.widgetWithText(ChoiceChip, 'two'));
      await tester.pump();
      expect(host.stops, 1);
      host.answerStatus(['a.txt', 'two.txt']);
      await tester.pump();
      // Counts that come all the same are not taken for this directory's.
      host.answerCounts({'a.txt': 7, 'one.txt': 7});
      await tester.pump();
      expect(find.text('two.txt'), findsOneWidget);
      expect(find.text('one.txt'), findsNothing);
      expect(find.text('+7'), findsNothing);
      host.answerCounts({'a.txt': 3, 'two.txt': 4});
      await tester.pump();
      expect(find.text('+3'), findsOneWidget);
      expect(find.text('+4'), findsOneWidget);
    });
  });

  group('resolveWorkingTreeChangesDirectory', () {
    test('prefers live paneContext.worktreePath over cwd and cached path', () {
      expect(
        resolveWorkingTreeChangesDirectory(
          paneContext: const TmuxPaneContext(
            currentPath: '/repo',
            worktreePath: '/repo.worktrees/feat-a',
          ),
          cachedWorktreePath: '/repo.worktrees/stale',
          nativeSessionCwd: '/repo',
          fallbackDirectory: '/repo',
        ),
        '/repo.worktrees/feat-a',
      );
    });

    test('uses cachedWorktreePath when live paneContext was not queried', () {
      expect(
        resolveWorkingTreeChangesDirectory(
          paneContext: null,
          cachedWorktreePath: '/repo.worktrees/feat-a',
          nativeSessionCwd: '/repo',
          fallbackDirectory: '/repo',
        ),
        '/repo.worktrees/feat-a',
      );
    });

    test('does not fall back to stale cachedWorktreePath after live clear', () {
      expect(
        resolveWorkingTreeChangesDirectory(
          paneContext: const TmuxPaneContext(currentPath: '/repo'),
          cachedWorktreePath: '/repo.worktrees/cleared',
          nativeSessionCwd: '/repo',
          fallbackDirectory: '/repo',
        ),
        '/repo',
      );
      expect(
        resolveWorkingTreeChangesDirectory(
          paneContext: const TmuxPaneContext(currentPath: '/repo/sub'),
          cachedWorktreePath: '/repo.worktrees/cleared',
          fallbackDirectory: '/repo',
        ),
        '/repo/sub',
      );
    });

    test(
      'falls back to nativeSessionCwd, currentPath, then fallbackDirectory',
      () {
        expect(
          resolveWorkingTreeChangesDirectory(
            paneContext: const TmuxPaneContext(currentPath: '/pane-dir'),
            nativeSessionCwd: '/acp-cwd',
            fallbackDirectory: '/fallback',
          ),
          '/acp-cwd',
        );
        expect(
          resolveWorkingTreeChangesDirectory(
            paneContext: const TmuxPaneContext(currentPath: '/pane-dir'),
            fallbackDirectory: '/fallback',
          ),
          '/pane-dir',
        );
        expect(
          resolveWorkingTreeChangesDirectory(
            paneContext: null,
            fallbackDirectory: '/fallback',
          ),
          '/fallback',
        );
      },
    );

    test('orders multiple worktrees first, appends base cwd, deduplicates', () {
      expect(
        resolveWorkingTreeChangesDirectories(
          paneContext: const TmuxPaneContext(
            currentPath: '/repo/',
            worktreePath: '/repo.worktrees/feat-b',
            worktreePaths: [
              '/repo.worktrees/feat-b',
              '/repo.worktrees/feat-a',
              '/repo',
            ],
          ),
          fallbackDirectory: '/repo',
        ),
        ['/repo.worktrees/feat-b', '/repo.worktrees/feat-a', '/repo'],
      );
      expect(
        resolveWorkingTreeChangesDirectories(
          paneContext: null,
          cachedWorktreePaths: const [
            '/repo.worktrees/feat-b',
            '/repo.worktrees/feat-a',
          ],
          nativeSessionCwd: '/repo',
        ),
        ['/repo.worktrees/feat-b', '/repo.worktrees/feat-a', '/repo'],
      );
    });

    test('disambiguates colliding directory basenames', () {
      expect(
        workingTreeDirectoryLabels(const [
          '/work/alpha/fix',
          '/work/beta/fix',
          '/work/repo',
        ]),
        ['alpha/fix', 'beta/fix', 'repo'],
      );
    });

    test('preserves trailing spaces in worktree directory names', () {
      expect(
        resolveWorkingTreeChangesDirectories(
          paneContext: const TmuxPaneContext(
            currentPath: '/repo',
            worktreePaths: ['/repo/feature ', '/repo/feature'],
          ),
        ),
        ['/repo/feature ', '/repo/feature', '/repo'],
      );
    });
  });

  testWidgets('switches between multiple active worktrees and hides on diff', (
    tester,
  ) async {
    final service = FakeGitWorkingTreeService(
      snapshots: [
        GitWorkingTreeSnapshot(
          state: GitWorkingTreeState.ready,
          refreshedAt: refreshedAt,
          files: const [modifiedFile],
          repositoryRoot: '/repo.worktrees/feat-b',
          branch: 'feat/b',
        ),
        GitWorkingTreeSnapshot(
          state: GitWorkingTreeState.ready,
          refreshedAt: refreshedAt,
          files: const [stagedRename],
          repositoryRoot: '/repo.worktrees/feat-a',
          branch: 'feat/a',
        ),
      ],
      diffs: {'docs/guide.md': twoHunkDiff()},
    );

    final host = await _pumpSheet(
      tester,
      service: service,
      directory: '/repo.worktrees/feat-b',
      directories: const [
        '/repo.worktrees/feat-b',
        '/repo.worktrees/feat-a',
        '/repo',
      ],
    );

    expect(service.statusDirectories, ['/repo.worktrees/feat-b']);
    expect(find.widgetWithText(ChoiceChip, 'feat-b'), findsOneWidget);
    expect(find.widgetWithText(ChoiceChip, 'feat-a'), findsOneWidget);
    expect(find.widgetWithText(ChoiceChip, 'repo'), findsOneWidget);
    expect(find.text('main.dart'), findsOneWidget);

    await tester.tap(find.widgetWithText(ChoiceChip, 'feat-a'));
    await tester.pumpAndSettle();
    expect(service.statusDirectories, [
      '/repo.worktrees/feat-b',
      '/repo.worktrees/feat-a',
    ]);
    expect(find.text('guide.md'), findsOneWidget);

    // Opening a file diff hides the switcher so the diff uses full height.
    await tester.tap(find.text('guide.md'));
    await tester.pumpAndSettle();
    expect(find.byType(ChoiceChip), findsNothing);

    // Asking the agent from a multi-worktree sheet names the active checkout.
    await tester.tap(askAgent.first);
    await tester.pumpAndSettle();
    expect(host.prompt, contains('in /repo.worktrees/feat-a):'));
  });

  testWidgets(
    'defaults to base branch view, toggles to uncommitted, and switches base branch',
    (tester) async {
      const mergeBase = '0123456789abcdef0123456789abcdef01234567';
      const branchFile = GitChangedFile(
        path: 'lib/feature.dart',
        group: GitChangeGroup.branch,
        kind: GitChangeKind.modified,
        counts: GitLineCounts(added: 14, removed: 2),
      );
      const releaseOnlyFile = GitChangedFile(
        path: 'lib/release_note.dart',
        group: GitChangeGroup.branch,
        kind: GitChangeKind.added,
        counts: GitLineCounts(added: 5, removed: 0),
      );
      final service = FakeGitWorkingTreeService(
        snapshots: [
          GitWorkingTreeSnapshot(
            state: GitWorkingTreeState.ready,
            refreshedAt: refreshedAt,
            repositoryRoot: '/home/dev/monkeyssh',
            branch: 'feat/base-ui',
            baseBranch: 'origin/main',
            baseMergeBase: mergeBase,
            baseBranchCandidates: const [
              'origin/main',
              'main',
              'origin/release-2.0',
            ],
            baseFiles: const [branchFile, untrackedFile],
          ),
          GitWorkingTreeSnapshot(
            state: GitWorkingTreeState.ready,
            refreshedAt: refreshedAt,
            repositoryRoot: '/home/dev/monkeyssh',
            branch: 'feat/base-ui',
            baseBranch: 'origin/release-2.0',
            baseMergeBase: mergeBase,
            baseBranchCandidates: const [
              'origin/release-2.0',
              'origin/main',
              'main',
            ],
            baseFiles: const [releaseOnlyFile],
          ),
        ],
        diffs: {'lib/feature.dart': twoHunkDiff()},
      );

      final host = await _pumpSheet(tester, service: service);

      // Defaults to base branch view even when uncommitted is empty.
      expect(service.statusBaseRefs, [null]);
      expect(find.text('monkeyssh · feat/base-ui'), findsOneWidget);
      expect(find.widgetWithText(ChoiceChip, 'vs origin/main'), findsOneWidget);
      expect(find.widgetWithText(ChoiceChip, 'Uncommitted'), findsOneWidget);
      expect(find.text('changed · 1'), findsOneWidget);
      expect(find.text('untracked · 1'), findsOneWidget);
      expect(find.text('feature.dart'), findsOneWidget);

      // Switching to Uncommitted is instant (no extra status query) and shows clean state.
      await tester.tap(find.widgetWithText(ChoiceChip, 'Uncommitted'));
      await tester.pumpAndSettle();
      expect(service.statusDirectories.length, 1);
      expect(find.text('nothing to commit'), findsOneWidget);

      // Switch back to vs origin/main and open the base-branch picker.
      await tester.tap(find.widgetWithText(ChoiceChip, 'vs origin/main'));
      await tester.pumpAndSettle();
      await tester.tap(findTooltip('Change base branch'));
      await tester.pumpAndSettle();
      expect(find.text('Base branch'), findsOneWidget);
      await tester.tap(find.text('origin/release-2.0'));
      await tester.pumpAndSettle();

      expect(service.statusBaseRefs, [null, 'origin/release-2.0']);
      expect(
        find.widgetWithText(ChoiceChip, 'vs origin/release-2.0'),
        findsOneWidget,
      );
      expect(find.text('release_note.dart'), findsOneWidget);

      // Re-opening the picker now offers Auto-detect reset.
      await tester.tap(findTooltip('Change base branch'));
      await tester.pumpAndSettle();
      expect(find.text('Auto-detect base branch'), findsOneWidget);
      await tester.tap(find.text('Auto-detect base branch'));
      await tester.pumpAndSettle();
      expect(service.statusBaseRefs, [null, 'origin/release-2.0', null]);
      expect(host.prompt, isNull);
    },
  );

  testWidgets(
    'loads branch diff against merge-base and names base branch in Ask agent prompt',
    (tester) async {
      const mergeBase = '0123456789abcdef0123456789abcdef01234567';
      const branchFile = GitChangedFile(
        path: 'lib/feature.dart',
        group: GitChangeGroup.branch,
        kind: GitChangeKind.modified,
        counts: GitLineCounts(added: 6, removed: 2),
      );
      final service = FakeGitWorkingTreeService(
        snapshots: [
          GitWorkingTreeSnapshot(
            state: GitWorkingTreeState.ready,
            refreshedAt: refreshedAt,
            repositoryRoot: '/home/dev/monkeyssh',
            branch: 'feat/base-ui',
            baseBranch: 'origin/main',
            baseMergeBase: mergeBase,
            baseBranchCandidates: const ['origin/main'],
            baseFiles: const [branchFile],
          ),
        ],
        diffs: {'lib/feature.dart': twoHunkDiff()},
      );
      final host = await _pumpSheet(tester, service: service);
      await tester.tap(find.text('feature.dart'));
      await tester.pumpAndSettle();
      expect(service.diffRequests, ['branch:lib/feature.dart']);
      expect(service.diffBaseCommits, [mergeBase]);
      expect(find.text('vs origin/main · lib'), findsOneWidget);
      expect(find.widgetWithText(ChoiceChip, 'vs origin/main'), findsNothing);

      await tester.tap(askAgent.first);
      await tester.pumpAndSettle();
      expect(
        host.prompt,
        contains(
          'About this hunk in lib/feature.dart (a change vs origin/main in the '
          'working tree):',
        ),
      );
    },
  );

  testWidgets('shows empty state when branch matches base', (tester) async {
    const mergeBase = '0123456789abcdef0123456789abcdef01234567';
    final matchingService = FakeGitWorkingTreeService(
      snapshots: [
        GitWorkingTreeSnapshot(
          state: GitWorkingTreeState.ready,
          refreshedAt: refreshedAt,
          repositoryRoot: '/home/dev/monkeyssh',
          branch: 'feat/clean',
          baseBranch: 'origin/main',
          baseMergeBase: mergeBase,
          baseBranchCandidates: const ['origin/main'],
        ),
      ],
    );
    await _pumpSheet(tester, service: matchingService);
    expect(find.text('no changes vs origin/main'), findsOneWidget);
  });

  testWidgets('shows empty state when base branch has unrelated history', (
    tester,
  ) async {
    final orphanService = FakeGitWorkingTreeService(
      snapshots: [
        GitWorkingTreeSnapshot(
          state: GitWorkingTreeState.ready,
          refreshedAt: refreshedAt,
          repositoryRoot: '/home/dev/monkeyssh',
          branch: 'orphan',
          baseBranch: 'origin/main',
          baseBranchCandidates: const ['origin/main'],
        ),
      ],
    );
    await _pumpSheet(tester, service: orphanService);
    expect(find.text('no common history'), findsOneWidget);
  });

  testWidgets(
    'allows typing an unlisted base ref and pads picker above mobile keyboard',
    (tester) async {
      const mergeBase = '0123456789abcdef0123456789abcdef01234567';
      const oldBranchFile = GitChangedFile(
        path: 'lib/legacy.dart',
        group: GitChangeGroup.branch,
        kind: GitChangeKind.modified,
      );
      final service = FakeGitWorkingTreeService(
        snapshots: [
          GitWorkingTreeSnapshot(
            state: GitWorkingTreeState.ready,
            refreshedAt: refreshedAt,
            repositoryRoot: '/home/dev/monkeyssh',
            branch: 'feat/base-ui',
            baseBranch: 'origin/main',
            baseMergeBase: mergeBase,
            baseBranchCandidates: const ['origin/main', 'main'],
          ),
          GitWorkingTreeSnapshot(
            state: GitWorkingTreeState.ready,
            refreshedAt: refreshedAt,
            repositoryRoot: '/home/dev/monkeyssh',
            branch: 'feat/base-ui',
            baseBranch: 'origin/release-1.0',
            baseMergeBase: mergeBase,
            baseBranchCandidates: const ['origin/release-1.0', 'origin/main'],
            baseFiles: const [oldBranchFile],
          ),
        ],
      );

      await _pumpSheet(tester, service: service);
      await tester.tap(findTooltip('Change base branch'));
      await tester.pumpAndSettle();

      // Simulate mobile keyboard opening while filtering.
      tester.view.viewInsets = const FakeViewPadding(bottom: 600);
      addTearDown(tester.view.resetViewInsets);
      await tester.enterText(find.byType(TextField), 'origin/release-1.0');
      await tester.pumpAndSettle();

      expect(find.text('Use "origin/release-1.0"'), findsOneWidget);
      await tester.tap(find.text('Use "origin/release-1.0"'));
      await tester.pumpAndSettle();

      expect(service.statusBaseRefs, [null, 'origin/release-1.0']);
      expect(find.text('legacy.dart'), findsOneWidget);
    },
  );

  testWidgets(
    'shows base comparison error while keeping Uncommitted view usable',
    (tester) async {
      const unstagedFile = GitChangedFile(
        path: 'lib/wip.dart',
        group: GitChangeGroup.unstaged,
        kind: GitChangeKind.modified,
      );
      final service = FakeGitWorkingTreeService(
        snapshots: [
          GitWorkingTreeSnapshot(
            state: GitWorkingTreeState.ready,
            refreshedAt: refreshedAt,
            repositoryRoot: '/home/dev/monkeyssh',
            branch: 'feat/x',
            files: const [unstagedFile],
            baseBranch: 'origin/main',
            baseMergeBase: '0123456789abcdef0123456789abcdef01234567',
            baseBranchCandidates: const ['origin/main'],
            baseError: GitBaseComparisonError.diffFailed,
            baseExitCode: 128,
          ),
        ],
      );

      await _pumpSheet(tester, service: service);
      expect(find.text('base diff failed'), findsOneWidget);
      expect(find.text('no changes vs origin/main'), findsNothing);

      // Switching to Uncommitted still shows the working tree changes.
      await tester.tap(find.widgetWithText(ChoiceChip, 'Uncommitted'));
      await tester.pumpAndSettle();
      expect(find.text('wip.dart'), findsOneWidget);
    },
  );

  testWidgets('shows missing base branch error when ref is not found', (
    tester,
  ) async {
    final service = FakeGitWorkingTreeService(
      snapshots: [
        GitWorkingTreeSnapshot(
          state: GitWorkingTreeState.ready,
          refreshedAt: refreshedAt,
          repositoryRoot: '/home/dev/monkeyssh',
          branch: 'feat/x',
          baseBranch: 'origin/missing',
          baseBranchCandidates: const ['origin/missing', 'origin/main'],
          baseError: GitBaseComparisonError.refNotFound,
        ),
      ],
    );
    await _pumpSheet(tester, service: service);
    expect(find.text('base branch not found'), findsOneWidget);
  });

  testWidgets(
    'shows truncation notice instead of clean empty state when baseFiles is empty and truncated',
    (tester) async {
      final service = FakeGitWorkingTreeService(
        snapshots: [
          GitWorkingTreeSnapshot(
            state: GitWorkingTreeState.ready,
            refreshedAt: refreshedAt,
            repositoryRoot: '/home/dev/monkeyssh',
            branch: 'feat/huge',
            baseBranch: 'origin/main',
            baseMergeBase: '0123456789abcdef0123456789abcdef01234567',
            baseBranchCandidates: const ['origin/main'],
            baseTruncated: true,
          ),
        ],
      );

      await _pumpSheet(tester, service: service);
      expect(find.text('no changes vs origin/main'), findsNothing);
      expect(
        find.text(
          'Too many changes to read in full, so some files or line counts are '
          'missing.',
        ),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'shows truncation notice rather than no common history when base metadata is truncated',
    (tester) async {
      final service = FakeGitWorkingTreeService(
        snapshots: [
          GitWorkingTreeSnapshot(
            state: GitWorkingTreeState.ready,
            refreshedAt: refreshedAt,
            repositoryRoot: '/home/dev/monkeyssh',
            branch: 'feat/huge',
            baseBranch: 'origin/main',
            baseBranchCandidates: const ['origin/main'],
            baseTruncated: true,
          ),
        ],
      );

      await _pumpSheet(tester, service: service);
      expect(find.text('no common history'), findsNothing);
      expect(
        find.text(
          'Too many changes to read in full, so some files or line counts are '
          'missing.',
        ),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'shows Compare base picker on single-branch repos with empty candidate lists',
    (tester) async {
      const mergeBase = '0123456789abcdef0123456789abcdef01234567';
      const tagFile = GitChangedFile(
        path: 'lib/release.dart',
        group: GitChangeGroup.branch,
        kind: GitChangeKind.modified,
      );
      final service = FakeGitWorkingTreeService(
        snapshots: [
          GitWorkingTreeSnapshot(
            state: GitWorkingTreeState.ready,
            refreshedAt: refreshedAt,
            repositoryRoot: '/home/dev/monkeyssh',
            branch: 'main',
          ),
          GitWorkingTreeSnapshot(
            state: GitWorkingTreeState.ready,
            refreshedAt: refreshedAt,
            repositoryRoot: '/home/dev/monkeyssh',
            branch: 'main',
            baseBranch: 'v1.0.0',
            baseMergeBase: mergeBase,
            baseBranchCandidates: const ['v1.0.0'],
            baseFiles: const [tagFile],
          ),
        ],
      );

      await _pumpSheet(tester, service: service);
      expect(find.text('Compare base'), findsOneWidget);
      await tester.tap(findTooltip('Change base branch'));
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField), 'v1.0.0');
      await tester.pumpAndSettle();
      await tester.tap(find.text('Use "v1.0.0"'));
      await tester.pumpAndSettle();

      expect(service.statusBaseRefs, [null, 'v1.0.0']);
      expect(find.text('release.dart'), findsOneWidget);
    },
  );
}
