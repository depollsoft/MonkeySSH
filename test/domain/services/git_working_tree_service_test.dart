// ignore_for_file: public_member_api_docs

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:monkeyssh/data/database/database.dart';
import 'package:monkeyssh/data/repositories/host_repository.dart';
import 'package:monkeyssh/data/security/secret_encryption_service.dart';
import 'package:monkeyssh/domain/models/git_working_tree.dart';
import 'package:monkeyssh/domain/services/app_review_demo_service.dart';
import 'package:monkeyssh/domain/services/git_working_tree_service.dart';
import 'package:monkeyssh/domain/services/remote_file_service.dart'
    show shellEscapePosix;
import 'package:monkeyssh/domain/services/ssh_exec_queue.dart';
import 'package:monkeyssh/domain/services/ssh_service.dart';

import '../../helpers/mock_ssh_exec_session.dart';

const _marker = '__MSSH_GIT_test__';

/// Runs a script the way sshd would: [loginShell] parses only
/// [kGitHostCommandLine] and the script arrives on stdin. Real git runs with
/// global and system config ignored so the developer's config cannot leak in.
GitCommandRunner _localRunner({
  required String home,
  String loginShell = '/bin/sh',
  String? workingDirectory,
  Map<String, String> environment = const {},
}) => (script, {required maxBytes, required timeout}) async {
  final process = await Process.start(
    loginShell,
    ['-c', kGitHostCommandLine],
    workingDirectory: workingDirectory,
    environment: {
      'HOME': home,
      'GIT_CONFIG_GLOBAL': '/dev/null',
      'GIT_CONFIG_NOSYSTEM': '1',
      ...environment,
    },
  );
  process.stdin.add(utf8.encode(script));
  await process.stdin.close();
  final bytes = BytesBuilder(copy: false);
  var truncated = false;
  final stderr = process.stderr.drain<void>();
  await for (final chunk in process.stdout) {
    final remaining = maxBytes - bytes.length;
    if (chunk.length > remaining) {
      bytes.add(chunk.sublist(0, remaining));
      truncated = true;
      process.kill();
      break;
    }
    bytes.add(chunk);
  }
  await process.exitCode.timeout(timeout);
  await stderr;
  return GitCommandOutput(
    stdout: const Utf8Decoder(allowMalformed: true).convert(bytes.takeBytes()),
    truncated: truncated,
  );
};

/// Wraps [runner] so every script reads at most [cap] bytes.
GitCommandRunner _capped(GitCommandRunner runner, int cap) =>
    (script, {required maxBytes, required timeout}) =>
        runner(script, maxBytes: cap, timeout: timeout);

/// File names built to break out of shell quoting. Each tries to create a
/// `CANARY*` file through command substitution, a backtick, `;`, or the
/// backslash-quote sequences fish reads differently from POSIX shells.
const _hostileNames = [
  r"q'$(touch CANARY1)'.txt",
  r"b\'$(touch CANARY2)\'.txt",
  r'n"$(touch CANARY3)".txt',
  't`touch CANARY4`.txt',
  's;touch CANARY5;.txt',
  r"e\';touch CANARY6;'\.txt",
];

class _FakeSshClient extends Fake implements SSHClient {}

/// Records what an SSH session was asked to run and what reached stdin.
class _RecordingSshSession extends Fake implements SshSession {
  _RecordingSshSession(this.reply);

  /// Builds stdout for a script, or null for a command that never ends.
  final String? Function(String script) reply;
  final commandLines = <String>[];
  final scripts = <String>[];
  final priorities = <SshExecPriority>[];

  /// When set, queued jobs start only once it completes.
  Completer<void>? gate;

  /// When set, channels open only once it completes.
  Completer<void>? opening;

  @override
  SSHClient get client => _FakeSshClient();

  @override
  Future<T> runQueuedExec<T>(
    Future<T> Function() operation, {
    SshExecPriority priority = SshExecPriority.normal,
  }) {
    priorities.add(priority);
    final gate = this.gate;
    return gate == null
        ? runQueuedSshExec(
            identityHashCode(this),
            operation,
            priority: priority,
          )
        : gate.future.then((_) => operation());
  }

  @override
  Future<SSHSession> execute(String command, {SSHPtyConfig? pty}) async {
    commandLines.add(command);
    await opening?.future;
    final exec = MockSessionWithChannel();
    // Closed by the code under test once the script is written.
    // ignore: close_sinks
    final stdin = StreamController<Uint8List>();
    final stdout = StreamController<Uint8List>();
    final done = Completer<void>();
    final received = BytesBuilder();
    stdin.stream.listen(
      received.add,
      onDone: () {
        final script = utf8.decode(received.takeBytes());
        scripts.add(script);
        final output = reply(script);
        if (output == null) return;
        stdout.add(Uint8List.fromList(utf8.encode(output)));
        unawaited(stdout.close());
        done.complete();
      },
    );
    when(() => exec.stdin).thenReturn(stdin.sink);
    when(() => exec.stdout).thenAnswer((_) => stdout.stream);
    when(() => exec.stderr).thenAnswer((_) => const Stream.empty());
    when(() => exec.done).thenAnswer((_) => done.future);
    when(exec.close).thenReturn(null);
    when(exec.channel.destroy).thenReturn(null);
    return exec;
  }
}

/// Answers the status and counts scripts for one changed file.
String _trackedChangeReply(String script) {
  final marker = RegExp(
    r"^m='([^']+)'$",
    multiLine: true,
  ).firstMatch(script)!.group(1)!;
  return script.contains('--porcelain')
      ? '$marker:root\n/srv/x\n$marker:status\n'
            '1 .M N... 100644 100644 100644 a a model.bin\u0000'
            '\n$marker:status-exit:0\n'
      : '\n$marker:unstaged\n7\t2\tmodel.bin\u0000\n$marker:unstaged-end\n'
            '\n$marker:staged\n\n$marker:staged-end\n';
}

Future<void> _git(Directory repo, List<String> args) async {
  final result = await Process.run(
    'git',
    [
      '-c',
      'user.email=test@example.com',
      '-c',
      'user.name=Test',
      '-c',
      'init.defaultBranch=main',
      '-c',
      'commit.gpgsign=false',
      ...args,
    ],
    workingDirectory: repo.path,
    environment: {'GIT_CONFIG_GLOBAL': '/dev/null', 'GIT_CONFIG_NOSYSTEM': '1'},
  );
  if (result.exitCode != 0) {
    fail('git ${args.join(' ')} failed: ${result.stderr}');
  }
}

void _write(Directory repo, String path, String contents) {
  File('${repo.path}/$path')
    ..createSync(recursive: true)
    ..writeAsStringSync(contents);
}

GitChangedFile _untracked(String path) => GitChangedFile(
  path: path,
  group: GitChangeGroup.untracked,
  kind: GitChangeKind.untracked,
);

GitChangedFile _file(
  GitWorkingTreeSnapshot snapshot,
  GitChangeGroup group,
  String path,
) => snapshot.files.singleWhere(
  (file) => file.group == group && file.path == path,
);

void _copyDirectorySync(Directory source, Directory destination) {
  destination.createSync(recursive: true);
  for (final entity in source.listSync(followLinks: false)) {
    final targetPath =
        '${destination.path}${Platform.pathSeparator}${entity.uri.pathSegments.where((segment) => segment.isNotEmpty).last}';
    if (entity is Directory) {
      _copyDirectorySync(entity, Directory(targetPath));
    } else if (entity is File) {
      entity.copySync(targetPath);
    } else if (entity is Link) {
      Link(targetPath).createSync(entity.targetSync());
    }
  }
}

void main() {
  group('parseGitNumstatZ', () {
    test('reads text, binary, and rename entries', () {
      final counts = parseGitNumstatZ(
        [
          '3\t1\tlib/a.dart',
          '-\t-\tassets/logo.png',
          '0\t0\t',
          'old name.txt',
          'new name.txt',
          '2\t0\tst.txt',
          '',
        ].join('\u0000'),
      );
      expect(counts['lib/a.dart'], const GitLineCounts(added: 3, removed: 1));
      expect(counts['assets/logo.png'], const GitLineCounts.binary());
      expect(counts['new name.txt'], const GitLineCounts(added: 0, removed: 0));
      expect(counts.containsKey('old name.txt'), isFalse);
      expect(counts['st.txt'], const GitLineCounts(added: 2, removed: 0));
    });

    test('keeps the last entry for a repeated unmerged path', () {
      final counts = parseGitNumstatZ('0\t0\tf\u00004\t0\tf\u0000');
      expect(counts['f'], const GitLineCounts(added: 4, removed: 0));
    });

    test('ignores empty and malformed output', () {
      expect(parseGitNumstatZ(''), isEmpty);
      expect(parseGitNumstatZ('nonsense\u0000x\ty\tz\u0000'), isEmpty);
    });
  });

  group('parseGitStatusPorcelainV2Z', () {
    const oid = '0000000000000000000000000000000000000000';
    String ordinary(String code, String path, {String sub = 'N...'}) =>
        '1 $code $sub 100644 100644 100644 $oid $oid $path';

    test('splits staged, unstaged, untracked, renamed and conflicts', () {
      final parsed = parseGitStatusPorcelainV2Z(
        [
          '# branch.oid abc',
          '# branch.head feature/x',
          ordinary('.M', 'lib/a dart.dart'),
          ordinary('AM', 'st.txt'),
          '2 R. N... 100644 100644 100644 $oid $oid R100 renamed.txt',
          'sp ace.txt',
          'u UU N... 100644 100644 100644 100644 $oid $oid $oid conflict.txt',
          '? new dir/file.txt',
          ordinary('.M', 'vendor/lib', sub: 'SC..'),
          '',
        ].join('\u0000'),
      );
      expect(parsed.branch, 'feature/x');
      expect(parsed.detached, isFalse);
      expect(parsed.truncated, isFalse);
      expect(
        [
          for (final file in parsed.files)
            '${file.group.name}:${file.kind.name}:${file.path}',
        ],
        [
          'conflicted:conflicted:conflict.txt',
          'staged:renamed:renamed.txt',
          'staged:added:st.txt',
          'unstaged:modified:lib/a dart.dart',
          'unstaged:modified:st.txt',
          'unstaged:modified:vendor/lib',
          'untracked:untracked:new dir/file.txt',
        ],
      );
      final renamed = parsed.files.firstWhere((f) => f.path == 'renamed.txt');
      expect(renamed.originalPath, 'sp ace.txt');
      final conflict = parsed.files.first;
      expect(conflict.statusCode, 'UU');
      expect(
        parsed.files.singleWhere((f) => f.path == 'vendor/lib').isSubmodule,
        isTrue,
      );
    });

    test('reports a detached HEAD', () {
      final parsed = parseGitStatusPorcelainV2Z(
        '# branch.oid abc\u0000# branch.head (detached)\u0000',
      );
      expect(parsed.detached, isTrue);
      expect(parsed.branch, isNull);
      expect(parsed.files, isEmpty);
    });

    test('drops a partial trailing entry from cut-off output', () {
      final parsed = parseGitStatusPorcelainV2Z(
        '? one.txt\u0000? two.txt\u0000? thr',
        complete: false,
      );
      expect(parsed.files.map((f) => f.path), ['one.txt', 'two.txt']);
      expect(parsed.truncated, isTrue);
    });

    test('caps the number of entries', () {
      final parsed = parseGitStatusPorcelainV2Z(
        [for (var i = 0; i < 10; i++) '? f$i.txt', ''].join('\u0000'),
        maxEntries: 4,
      );
      expect(parsed.files, hasLength(4));
      expect(parsed.truncated, isTrue);
    });

    test('keeps the cap when one record adds two entries', () {
      final parsed = parseGitStatusPorcelainV2Z(
        [ordinary('AM', 'a.txt'), ordinary('AM', 'b.txt'), ''].join('\u0000'),
        maxEntries: 3,
      );
      expect(parsed.files, hasLength(3));
      expect(parsed.truncated, isTrue);
    });
  });

  group('parseGitWorkingTreeOutput', () {
    final at = DateTime(2026, 10, 9, 14, 3, 12);

    for (final (section, state) in [
      ('no-git', GitWorkingTreeState.gitUnavailable),
      ('no-dir', GitWorkingTreeState.missingDirectory),
      ('unsafe', GitWorkingTreeState.unsafeRepository),
      ('not-repo', GitWorkingTreeState.notRepository),
    ]) {
      test('maps $section to $state', () {
        final snapshot = parseGitWorkingTreeOutput(
          '$_marker:$section\n',
          marker: _marker,
          outputTruncated: false,
          refreshedAt: at,
        );
        expect(snapshot.state, state);
        expect(snapshot.refreshedAt, at);
      });
    }

    test('reports a failing git status with its exit code', () {
      final snapshot = parseGitWorkingTreeOutput(
        '$_marker:root\n/r\n$_marker:status\n\n$_marker:status-exit:128\n',
        marker: _marker,
        outputTruncated: false,
        refreshedAt: at,
      );
      expect(snapshot.state, GitWorkingTreeState.failed);
      expect(snapshot.exitCode, 128);
    });

    test('reports a git that cannot run with its exit code', () {
      final snapshot = parseGitWorkingTreeOutput(
        '$_marker:git-failed:69\n',
        marker: _marker,
        outputTruncated: false,
        refreshedAt: at,
      );
      expect(snapshot.state, GitWorkingTreeState.failed);
      expect(snapshot.exitCode, 69);
    });

    test('is truncated when the status section never finished', () {
      final snapshot = parseGitWorkingTreeOutput(
        [
          '$_marker:root\n/r\n$_marker:status\n# branch.head main\u0000',
          '1 .M N... 100644 100644 100644 x y a\u0000? b',
        ].join(),
        marker: _marker,
        outputTruncated: true,
        refreshedAt: at,
      );
      expect(snapshot.state, GitWorkingTreeState.ready);
      expect(snapshot.truncated, isTrue);
      expect(snapshot.repositoryRoot, '/r');
      expect(snapshot.files.single.path, 'a');
    });
  });

  group('parseGitTrackedCounts', () {
    const conflicted = GitChangedFile(
      path: 'a',
      group: GitChangeGroup.conflicted,
      kind: GitChangeKind.conflicted,
    );
    const staged = GitChangedFile(
      path: 'a',
      group: GitChangeGroup.staged,
      kind: GitChangeKind.modified,
    );
    const branch = GitChangedFile(
      path: 'b',
      group: GitChangeGroup.branch,
      kind: GitChangeKind.modified,
    );

    test('counts only the diffs that the listed files need', () {
      List<String> compared(List<GitChangedFile> files) => [
        for (final diff in gitDiffsToCount(files, baseCommit: 'abc'))
          diff.compare,
      ];
      expect(compared([staged]), ['--cached']);
      expect(compared([conflicted, staged]), ['', '--cached']);
      expect(compared([conflicted, branch, _untracked('u')]), ['', "'abc' --"]);
      expect(compared([_untracked('u')]), isEmpty);
    });

    test('gives each group the counts of its own diff', () {
      final counts = parseGitTrackedCounts(
        '\n$_marker:unstaged\n1\t2\ta\u0000\n$_marker:unstaged-end\n'
        '\n$_marker:staged\n3\t4\ta\u0000\n$_marker:staged-end\n',
        marker: _marker,
        diffs: gitDiffsToCount([conflicted, staged]),
      );
      const unstaged = {'a': GitLineCounts(added: 1, removed: 2)};
      expect(counts, {
        GitChangeGroup.unstaged: unstaged,
        GitChangeGroup.conflicted: unstaged,
        GitChangeGroup.staged: const {'a': GitLineCounts(added: 3, removed: 4)},
      });
    });

    test('drops a cut-off path instead of misattributing it', () {
      final counts = parseGitTrackedCounts(
        // The cap cut `src/ab` short, leaving a name that matches `src/a`.
        '\n$_marker:unstaged\n1\t1\tsrc/a\u00009\t9\tsrc/a',
        marker: _marker,
        diffs: gitDiffsToCount([conflicted, staged]),
      );
      expect(counts[GitChangeGroup.unstaged], const {
        'src/a': GitLineCounts(added: 1, removed: 1),
      });
      expect(counts[GitChangeGroup.staged], isEmpty);
    });
  });

  group('parseGitUnifiedDiff', () {
    test('splits header lines and hunks with line numbers', () {
      final diff = parseGitUnifiedDiff(
        'diff --git a/f b/f\n'
        'index 1..2 100644\n'
        '--- a/f\n'
        '+++ b/f\n'
        '@@ -1,3 +1,4 @@ void main()\n'
        ' a\n'
        '-b\n'
        '+B\n'
        ' c\n'
        '+d\n'
        '@@ -20 +21,2 @@\n'
        ' x\n'
        '+y\n',
        truncated: false,
      );
      expect(diff.headerLines, hasLength(4));
      expect(diff.binary, isFalse);
      expect(diff.hunks, hasLength(2));
      final first = diff.hunks.first;
      expect(first.header, '@@ -1,3 +1,4 @@ void main()');
      expect(first.lines, [' a', '-b', '+B', ' c', '+d']);
      expect(
        (first.oldStart, first.oldCount, first.newStart, first.newCount),
        (1, 3, 1, 4),
      );
      final second = diff.hunks.last;
      expect((second.oldStart, second.oldCount), (20, 1));
      expect((second.newStart, second.newCount), (21, 2));
      expect(gitUnchangedLinesBetween(null, first), 0);
      expect(gitUnchangedLinesBetween(first, second), 16);
    });

    test('reads combined conflict hunks', () {
      final diff = parseGitUnifiedDiff(
        'diff --cc f\n@@@ -1,2 -1,2 +1,6 @@@\n  a\n++<<<<<<< HEAD\n',
        truncated: false,
      );
      expect(diff.hunks.single.newStart, 1);
      expect(diff.hunks.single.newCount, 6);
      expect(diff.hunks.single.lines, ['  a', '++<<<<<<< HEAD']);
    });

    test('flags binary changes', () {
      final diff = parseGitUnifiedDiff(
        'diff --git a/x b/x\nBinary files a/x and b/x differ\n',
        truncated: false,
      );
      expect(diff.binary, isTrue);
      expect(diff.hunks, isEmpty);
    });
  });

  group('buildGitHunkPrompt', () {
    const file = GitChangedFile(
      path: 'lib/a.dart',
      group: GitChangeGroup.unstaged,
      kind: GitChangeKind.modified,
    );

    test('lengthens the fence past backticks in the hunk', () {
      final prompt = buildGitHunkPrompt(
        file: file,
        hunk: GitDiffHunk(header: '@@ -1 +1 @@', lines: const ['+```dart']),
      );
      expect(prompt, contains('````diff\n'));
      expect(prompt, contains('\n````\n'));
    });

    test('cuts long hunks and says how much is missing', () {
      final prompt = buildGitHunkPrompt(
        file: file,
        hunk: GitDiffHunk(
          header: '@@ -1,500 +1,500 @@',
          lines: [for (var i = 0; i < 500; i++) '+line $i'],
        ),
      );
      expect(prompt, contains('+line 199'));
      expect(prompt, isNot(contains('+line 200\n')));
      expect(prompt, contains('(300 more lines of this hunk not shown)'));
    });

    test('says when the diff cap may have cut the hunk short', () {
      final hunk = GitDiffHunk(header: '@@ -1 +1 @@', lines: const ['+a']);
      expect(
        buildGitHunkPrompt(file: file, hunk: hunk, cutOff: true),
        endsWith(
          '```\n(the diff was cut off at 512 KB, so this hunk may be '
          'incomplete)\n\n',
        ),
      );
      expect(
        buildGitHunkPrompt(file: file, hunk: hunk),
        isNot(contains('cut off')),
      );
    });
  });

  group('gitShellPathArgument', () {
    test('expands a leading tilde through HOME and quotes the rest', () {
      expect(gitShellPathArgument('~'), r'"$HOME"');
      const expected =
          r'"$HOME"'
          r"'/it'\''s here'";
      expect(gitShellPathArgument("~/it's here"), expected);
      expect(gitShellPathArgument('/srv/a b'), "'/srv/a b'");
      expect(gitShellPathArgument('-x'), "'./-x'");
    });
  });

  group('collectCappedSshExecOutput', () {
    late MockSessionWithChannel exec;
    late StreamController<Uint8List> stdout;
    late Completer<void> done;
    // Closed by the code under test.
    // ignore: close_sinks
    late StreamController<Uint8List> stdin;
    late List<int> stdinBytes;

    setUp(() {
      exec = MockSessionWithChannel();
      stdout = StreamController<Uint8List>();
      stdin = StreamController<Uint8List>();
      stdinBytes = <int>[];
      stdin.stream.listen(stdinBytes.addAll);
      done = Completer<void>();
      when(() => exec.stdin).thenReturn(stdin.sink);
      when(() => exec.stdout).thenAnswer((_) => stdout.stream);
      when(() => exec.stderr).thenAnswer((_) => const Stream.empty());
      when(() => exec.done).thenAnswer((_) => done.future);
      when(exec.close).thenReturn(null);
      when(() => exec.channel.destroy()).thenReturn(null);
    });

    tearDown(() async {
      await stdout.close();
    });

    test('returns all output and closes the channel normally', () async {
      final result = collectCappedSshExecOutput(
        exec,
        stdin: utf8.encode('echo hi\n'),
        maxBytes: 64,
        timeout: const Duration(seconds: 5),
      );
      await pumpEventQueue();
      expect(utf8.decode(stdinBytes), 'echo hi\n');
      expect(stdin.isClosed, isTrue);
      stdout
        ..add(Uint8List.fromList(utf8.encode('hello ')))
        ..add(Uint8List.fromList(utf8.encode('world')));
      await stdout.close();
      done.complete();
      final output = await result;
      expect(output.stdout, 'hello world');
      expect(output.truncated, isFalse);
      verify(exec.close).called(1);
      verifyNever(() => exec.channel.destroy());
    });

    test('stops at the cap and destroys the channel', () async {
      final result = collectCappedSshExecOutput(
        exec,
        maxBytes: 5,
        timeout: const Duration(seconds: 5),
      );
      stdout.add(Uint8List.fromList(utf8.encode('hello world')));
      final output = await result;
      expect(output.stdout, 'hello');
      expect(output.truncated, isTrue);
      verify(() => exec.channel.destroy()).called(1);
    });

    test('times out and destroys the channel', () async {
      await expectLater(
        collectCappedSshExecOutput(
          exec,
          maxBytes: 5,
          timeout: const Duration(milliseconds: 10),
        ),
        throwsA(isA<TimeoutException>()),
      );
      verify(() => exec.channel.destroy()).called(1);
      verifyNever(() => exec.kill(SSHSignal.TERM));
    });

    test('ends the command on the host when stopped', () async {
      final stop = Completer<void>();
      final result = collectCappedSshExecOutput(
        exec,
        maxBytes: 64,
        timeout: const Duration(seconds: 5),
        stop: stop.future,
      );
      await pumpEventQueue();
      verifyNever(() => exec.channel.destroy());
      stop.complete();
      await expectLater(result, throwsA(isA<SshExecStoppedException>()));
      verifyInOrder([
        () => exec.kill(SSHSignal.TERM),
        () => exec.channel.destroy(),
      ]);
    });

    test('ends a command that can be stopped when it times out', () async {
      await expectLater(
        collectCappedSshExecOutput(
          exec,
          maxBytes: 5,
          timeout: const Duration(milliseconds: 10),
          stop: Completer<void>().future,
        ),
        throwsA(isA<TimeoutException>()),
      );
      verifyInOrder([
        () => exec.kill(SSHSignal.TERM),
        () => exec.channel.destroy(),
      ]);
    });
  });

  group('GitWorkingTreeService.ssh', () {
    test('the login shell only ever sees the fixed command line', () async {
      final session = _RecordingSshSession((script) {
        final marker = RegExp(
          r"^m='([^']+)'$",
          multiLine: true,
        ).firstMatch(script)!.group(1)!;
        if (script.contains(':diff')) {
          return '$marker:diff\n\n$marker:exit:0\n';
        }
        if (script.contains(':counts')) {
          return '$marker:counts\n\n$marker:end\n';
        }
        return '$marker:not-repo\n';
      });
      final service = GitWorkingTreeService.ssh(session);
      const directory = r"/srv/x'$(touch CANARY)'\\";

      expect(
        (await service.loadStatus(directory)).state,
        GitWorkingTreeState.notRepository,
      );
      for (final name in _hostileNames) {
        await service.loadDiff(
          directory,
          GitChangedFile(
            path: name,
            group: GitChangeGroup.untracked,
            kind: GitChangeKind.untracked,
          ),
        );
      }
      await service.loadUntrackedCounts(directory, _hostileNames);

      // Every exec request is the constant line; paths only travel on stdin.
      expect(session.commandLines, hasLength(_hostileNames.length + 2));
      expect(session.commandLines.toSet(), {kGitHostCommandLine});
      expect(session.scripts, hasLength(session.commandLines.length));
      for (final script in session.scripts) {
        expect(script, contains(gitShellPathArgument(directory)));
      }
      final scripts = session.scripts.join();
      for (final name in _hostileNames) {
        expect(scripts, contains(shellEscapePosix('./$name')));
      }
    });

    test('reads the list without counts, then those at low priority', () async {
      final session = _RecordingSshSession(_trackedChangeReply);
      final service = GitWorkingTreeService.ssh(session);

      final list = await service.loadStatus('/srv/x');
      expect(list.files.single.counts, isNull);
      expect(session.scripts.single, isNot(contains('--numstat')));

      final counts = await service.loadTrackedCounts(list, list.files);
      expect(counts, {
        list.files.single.id: const GitLineCounts(added: 7, removed: 2),
      });
      expect(session.priorities, [SshExecPriority.normal, SshExecPriority.low]);
    });

    test('keeps the last list for as long as the connection', () async {
      final session = _RecordingSshSession(_trackedChangeReply);
      final service = GitWorkingTreeService.ssh(session);
      expect(service.recentStatus('/srv/x'), isNull);
      final list = await service.loadStatus('/srv/x');
      await service.loadStatus('/srv/y', baseRef: 'release');

      final reopened = GitWorkingTreeService.ssh(session);
      expect(reopened.recentStatus('/srv/x'), same(list));
      // A sheet opens on the base branch the host detects, never on this one.
      expect(reopened.recentStatus('/srv/y'), isNull);
      final reconnected = GitWorkingTreeService.ssh(
        _RecordingSshSession(_trackedChangeReply),
      );
      expect(reconnected.recentStatus('/srv/x'), isNull);
    });

    test('shares a status read that is still under way', () async {
      final session = _RecordingSshSession(_trackedChangeReply)
        ..gate = Completer<void>();
      final first = GitWorkingTreeService.ssh(session).loadStatus('/srv/x');
      final second = GitWorkingTreeService.ssh(session).loadStatus('/srv/x');
      final others = [
        GitWorkingTreeService.ssh(session).loadStatus('/srv/y'),
        GitWorkingTreeService.ssh(session)
            .loadStatus('/srv/x', baseRef: 'release'),
      ];
      session.gate!.complete();
      expect(await second, same(await first));
      await Future.wait(others);
      expect(session.scripts, hasLength(3));

      await GitWorkingTreeService.ssh(session).loadStatus('/srv/x');
      expect(session.scripts, hasLength(4));
    });

    test('a stopped count never starts, and the next one does', () async {
      final session = _RecordingSshSession(_trackedChangeReply);
      final service = GitWorkingTreeService.ssh(session);
      final list = await service.loadStatus('/srv/x');

      session.gate = Completer<void>();
      final stopped = service.loadTrackedCounts(list, list.files);
      service.stopCounts();
      final next = service.loadTrackedCounts(list, list.files);
      session.gate!.complete();
      await expectLater(stopped, throwsA(isA<SshExecStoppedException>()));
      expect(await next, isNotEmpty);
      expect(session.scripts, hasLength(2));
    });

    test('a count stopped halfway makes room for the next at once', () async {
      var answers = false;
      final session = _RecordingSshSession(
        (script) => answers || script.contains('--porcelain')
            ? _trackedChangeReply(script)
            : null,
      );
      final service = GitWorkingTreeService.ssh(session);
      final list = await service.loadStatus('/srv/x');

      final stopped = expectLater(
        service.loadTrackedCounts(list, list.files),
        throwsA(isA<SshExecStoppedException>()),
      );
      await pumpEventQueue();
      expect(session.scripts, hasLength(2));
      service.stopCounts();
      answers = true;
      // The host never closes the first channel, and one command at a time
      // runs at low priority.
      final next = service.loadTrackedCounts(list, list.files);
      expect(await next.timeout(const Duration(seconds: 2)), isNotEmpty);
      await stopped;
    });

    test('a count stopped while its channel opens is never sent', () async {
      final session = _RecordingSshSession(_trackedChangeReply);
      final service = GitWorkingTreeService.ssh(session);
      final list = await service.loadStatus('/srv/x');

      final opening = session.opening = Completer<void>();
      final stopped = expectLater(
        service.loadTrackedCounts(list, list.files),
        throwsA(isA<SshExecStoppedException>()),
      );
      await pumpEventQueue();
      expect(session.commandLines, hasLength(2));
      service.stopCounts();
      session.opening = null;
      final next = service.loadTrackedCounts(list, list.files);
      expect(await next.timeout(const Duration(seconds: 2)), isNotEmpty);
      await stopped;
      opening.complete();
      await pumpEventQueue();
      expect(session.scripts, hasLength(2));
    });

    test('reads untracked line counts at low priority', () async {
      final session = _RecordingSshSession((script) {
        final marker = RegExp(
          r"^m='([^']+)'$",
          multiLine: true,
        ).firstMatch(script)!.group(1)!;
        return '$marker:counts\n2\t0\t\u0000/dev/null\u0000./-\u0000\n'
            '$marker:end\n';
      });
      final service = GitWorkingTreeService.ssh(session);

      await service.loadStatus('/srv/x');
      await service.loadDiff('/srv/x', _untracked('-'));
      final counts = await service.loadUntrackedCounts('/srv/x', ['-']);

      // Counts are background work; status and diffs are what the user
      // waits on.
      expect(session.priorities, [
        SshExecPriority.normal,
        SshExecPriority.normal,
        SshExecPriority.low,
      ]);
      expect(counts, {'-': const GitLineCounts(added: 2, removed: 0)});
    });
  });

  group('the lists a connection keeps', () {
    late Map<String, String> status;
    late GitWorkingTreeService service;

    /// Status output for [files] changed files in a repository at `/r`.
    String changes(int files) => [
      '$_marker:root\n/r\n$_marker:status\n',
      for (var i = 0; i < files; i++)
        '1 .M N... 100644 100644 100644 a a f$i\u0000',
      '\n$_marker:status-exit:0\n',
    ].join();

    setUp(() {
      status = {};
      service = GitWorkingTreeService((
        script, {
        required maxBytes,
        required timeout,
      }) async {
        final directory = status.keys.firstWhere(
          (path) => script.contains('cd ${gitShellPathArgument(path)} '),
        );
        return GitCommandOutput(stdout: status[directory]!, truncated: false);
      }, markerFactory: () => _marker);
    });

    test('are those of the last directories read', () async {
      final directories = [
        for (var i = 0; i <= kGitKeptStatusLimit; i++) '/d$i',
      ];
      for (final directory in directories) {
        status[directory] = changes(1);
      }
      for (final directory in directories.take(kGitKeptStatusLimit)) {
        await service.loadStatus(directory);
      }
      // Reading the first again makes the second the oldest.
      await service.loadStatus(directories.first);
      await service.loadStatus(directories.last);
      expect(
        [
          for (final directory in directories)
            if (service.recentStatus(directory) == null) directory,
        ],
        ['/d1'],
      );
    });

    test('hold a limited number of files', () async {
      for (final directory in ['/a', '/b', '/c']) {
        status[directory] = changes(kGitKeptStatusMaxFiles ~/ 3 + 1);
        await service.loadStatus(directory);
      }
      expect(service.recentStatus('/a'), isNull);
      expect(service.recentStatus('/b'), isNotNull);
      expect(service.recentStatus('/c'), isNotNull);
    });

    test('go once the directory has no changes to list', () async {
      for (final empty in [changes(0), '$_marker:not-repo\n']) {
        status['/a'] = changes(1);
        await service.loadStatus('/a');
        expect(service.recentStatus('/a'), isNotNull);
        status['/a'] = empty;
        await service.loadStatus('/a');
        expect(service.recentStatus('/a'), isNull);
      }
    });
  });

  group('GitWorkingTreeService on the App Review demo host', () {
    late AppDatabase database;
    late SshService sshService;

    setUp(() {
      database = AppDatabase.forTesting(NativeDatabase.memory());
      sshService = SshService(
        hostRepository: HostRepository(
          database,
          SecretEncryptionService.forTesting(),
        ),
      );
    });

    tearDown(() async {
      await sshService.disconnectAll();
      await database.close();
    });

    test('shows a canned work tree instead of failing', () async {
      final hostId = await database
          .into(database.hosts)
          .insert(
            HostsCompanion.insert(
              label: '${AppReviewDemoService.demoHostLabelPrefix} Git',
              hostname: '127.0.0.1',
              port: const Value(2201),
              username: 'reviewer',
              tags: const Value('app-review,demo,monkeymux'),
            ),
          );
      final result = await sshService.connectToHost(hostId);
      expect(result.success, isTrue);
      final session = sshService.getSession(result.connectionId!)!;
      final service = GitWorkingTreeService.ssh(session);

      final snapshot = await service.loadStatus(
        '/home/reviewer/work/monkeyssh-demo',
      );
      expect(snapshot.state, GitWorkingTreeState.ready);
      expect(snapshot.branch, 'main');
      expect(snapshot.files, isNotEmpty);
      // The list has its counts already; asking for them fails nothing.
      await service.loadTrackedCounts(snapshot, snapshot.files);
      expect([
        for (final file in snapshot.files)
          if (file.group != GitChangeGroup.untracked) file.counts,
      ], allOf(isNotEmpty, everyElement(isNotNull)));
      for (final file in snapshot.files) {
        final diff = await service.loadDiff(snapshot.repositoryRoot!, file);
        expect(diff.failed, isFalse, reason: file.path);
        expect(diff.hunks, isNotEmpty, reason: file.path);
      }
      final untracked = snapshot.filesIn(GitChangeGroup.untracked);
      final counts = await service.loadUntrackedCounts(
        snapshot.repositoryRoot!,
        [for (final file in untracked) file.path],
      );
      expect(counts.keys, [for (final file in untracked) file.path]);

      expect(
        (await service.loadStatus('~/work/monkeyssh-demo/src')).state,
        GitWorkingTreeState.ready,
      );
      expect(
        (await service.loadStatus('/home/reviewer')).state,
        GitWorkingTreeState.notRepository,
      );
    });
  });

  group('GitWorkingTreeService against real git', () {
    late Directory templateTemp;
    late Directory templateRepo;
    late Directory temp;
    late Directory repo;
    late GitWorkingTreeService service;

    setUpAll(() async {
      templateTemp = Directory.systemTemp.createTempSync(
        'git_working_tree_template',
      );
      templateRepo = Directory('${templateTemp.path}/repo')..createSync();
      await _git(templateRepo, ['init', '-q']);
      _write(templateRepo, 'f1.txt', 'a\nb\nc\n');
      _write(templateRepo, 'sp ace.txt', 'x\n');
      _write(templateRepo, 'gone.txt', 'bye\n');
      _write(templateRepo, '[a]*.txt', 'glob\n');
      _write(templateRepo, 'a.txt', 'plain\n');
      await _git(templateRepo, ['add', '.']);
      await _git(templateRepo, ['commit', '-qm', 'init']);

      _write(templateRepo, 'f1.txt', 'a\nB\nc\nd\n');
      await _git(templateRepo, ['mv', 'sp ace.txt', 'renamed.txt']);
      File('${templateRepo.path}/gone.txt').deleteSync();
      _write(templateRepo, 'st.txt', 'staged\n');
      await _git(templateRepo, ['add', 'st.txt']);
      _write(templateRepo, 'st.txt', 'staged\nmore\n');
      _write(templateRepo, '[a]*.txt', 'glob\nchanged\n');
      _write(templateRepo, 'a.txt', 'plain\nalso changed\n');
      _write(templateRepo, 'untracked.txt', 'u1\nu2');
      _write(templateRepo, 'd/new.md', 'deep\n');
      _write(templateRepo, 'ünï.txt', 'unicode\n');
      File('${templateRepo.path}/bin.dat').writeAsBytesSync([0, 1, 2, 0, 3]);
    });

    tearDownAll(() {
      templateTemp.deleteSync(recursive: true);
    });

    setUp(() {
      temp = Directory.systemTemp.createTempSync('git_working_tree_test');
      repo = Directory('${temp.path}/repo');
      _copyDirectorySync(templateRepo, repo);
      service = GitWorkingTreeService(
        _localRunner(home: temp.path),
        markerFactory: () => _marker,
      );
    });

    tearDown(() {
      temp.deleteSync(recursive: true);
    });

    test('lists every changed file with correct counts', () async {
      final snapshot = await service.loadStatus('${repo.path}/d');
      expect(snapshot.state, GitWorkingTreeState.ready);
      expect(snapshot.branch, 'main');
      expect(snapshot.truncated, isFalse);
      expect(
        File(snapshot.repositoryRoot!).resolveSymbolicLinksSync(),
        repo.resolveSymbolicLinksSync(),
      );
      expect(
        [
          for (final file in snapshot.files)
            '${file.group.name}:${file.kind.name}:${file.path}',
        ],
        [
          'staged:renamed:renamed.txt',
          'staged:added:st.txt',
          'unstaged:modified:[a]*.txt',
          'unstaged:modified:a.txt',
          'unstaged:modified:f1.txt',
          'unstaged:deleted:gone.txt',
          'unstaged:modified:st.txt',
          'untracked:untracked:bin.dat',
          'untracked:untracked:d/new.md',
          'untracked:untracked:untracked.txt',
          'untracked:untracked:ünï.txt',
        ],
      );
      expect(
        _file(snapshot, GitChangeGroup.staged, 'renamed.txt').originalPath,
        'sp ace.txt',
      );
      final tracked = await service.loadTrackedCounts(snapshot, snapshot.files);
      expect(
        tracked[_file(snapshot, GitChangeGroup.staged, 'renamed.txt').id],
        const GitLineCounts(added: 0, removed: 0),
      );
      expect(
        tracked[_file(snapshot, GitChangeGroup.staged, 'st.txt').id],
        const GitLineCounts(added: 1, removed: 0),
      );
      expect(
        tracked[_file(snapshot, GitChangeGroup.unstaged, 'st.txt').id],
        const GitLineCounts(added: 1, removed: 0),
      );
      expect(
        tracked[_file(snapshot, GitChangeGroup.unstaged, 'f1.txt').id],
        const GitLineCounts(added: 2, removed: 1),
      );
      expect(
        tracked[_file(snapshot, GitChangeGroup.unstaged, 'gone.txt').id],
        const GitLineCounts(added: 0, removed: 1),
      );

      final untracked = snapshot.filesIn(GitChangeGroup.untracked);
      final counts = await service.loadUntrackedCounts(
        snapshot.repositoryRoot!,
        [for (final file in untracked) file.path],
      );
      expect(
        counts['untracked.txt'],
        const GitLineCounts(added: 2, removed: 0),
      );
      expect(counts['d/new.md'], const GitLineCounts(added: 1, removed: 0));
      expect(counts['ünï.txt'], const GitLineCounts(added: 1, removed: 0));
      expect(counts['bin.dat'], const GitLineCounts.binary());
    });

    test('never writes the index while reading', () async {
      final index = File('${repo.path}/.git/index');
      // Touching a tracked file leaves stale stat data that a plain
      // `git status` would refresh by rewriting the index.
      File('${repo.path}/renamed.txt')
          .setLastModifiedSync(DateTime.now().add(const Duration(minutes: 1)));
      final before = index.readAsBytesSync();
      final beforeModified = index.lastModifiedSync();

      final snapshot = await service.loadStatus(repo.path);
      await service.loadTrackedCounts(snapshot, snapshot.files);
      for (final file in snapshot.files) {
        await service.loadDiff(snapshot.repositoryRoot!, file);
      }

      expect(index.readAsBytesSync(), before);
      expect(index.lastModifiedSync(), beforeModified);
      expect(File('${repo.path}/.git/index.lock').existsSync(), isFalse);
    });

    test('loads per-file diffs for each kind of change', () async {
      final snapshot = await service.loadStatus(repo.path);
      final root = snapshot.repositoryRoot!;

      final modified = await service.loadDiff(
        root,
        _file(snapshot, GitChangeGroup.unstaged, 'f1.txt'),
      );
      expect(modified.failed, isFalse);
      expect(modified.hunks.single.lines, [' a', '-b', '+B', ' c', '+d']);

      final renamed = await service.loadDiff(
        root,
        _file(snapshot, GitChangeGroup.staged, 'renamed.txt'),
      );
      expect(renamed.hunks, isEmpty);
      expect(renamed.headerLines, contains('rename from sp ace.txt'));
      expect(renamed.headerLines, contains('rename to renamed.txt'));

      final untracked = await service.loadDiff(
        root,
        _file(snapshot, GitChangeGroup.untracked, 'untracked.txt'),
      );
      expect(untracked.failed, isFalse);
      expect(untracked.hunks.single.lines, [
        '+u1',
        '+u2',
        r'\ No newline at end of file',
      ]);

      final binary = await service.loadDiff(
        root,
        _file(snapshot, GitChangeGroup.untracked, 'bin.dat'),
      );
      expect(binary.binary, isTrue);

      // A glob-like name must not also match `a.txt`.
      final glob = await service.loadDiff(
        root,
        _file(snapshot, GitChangeGroup.unstaged, '[a]*.txt'),
      );
      expect(glob.headerLines.first, contains('[a]*.txt'));
      expect(
        glob.headerLines.where((l) => l.startsWith('diff ')),
        hasLength(1),
      );
      expect(glob.hunks.single.lines, contains('+changed'));
    });

    test('an untracked file that vanished fails its diff', () async {
      final snapshot = await service.loadStatus(repo.path);
      final file = _file(snapshot, GitChangeGroup.untracked, 'untracked.txt');
      File('${repo.path}/untracked.txt').deleteSync();

      final diff = await service.loadDiff(snapshot.repositoryRoot!, file);
      expect(diff.failed, isTrue);

      // An empty untracked file also exits 1, but with a diff header.
      _write(repo, 'empty.txt', '');
      final empty = await service.loadDiff(
        snapshot.repositoryRoot!,
        const GitChangedFile(
          path: 'empty.txt',
          group: GitChangeGroup.untracked,
          kind: GitChangeKind.untracked,
        ),
      );
      expect(empty.failed, isFalse);
      expect(empty.hunks, isEmpty);
      expect(empty.headerLines, contains('new file mode 100644'));
    });

    test('reports conflicts with their porcelain code', () async {
      await _git(repo, ['add', '-A']);
      await _git(repo, ['commit', '-qm', 'base']);
      await _git(repo, ['checkout', '-qb', 'other']);
      _write(repo, 'f1.txt', 'theirs\n');
      await _git(repo, ['commit', '-qam', 'other']);
      await _git(repo, ['checkout', '-q', 'main']);
      _write(repo, 'f1.txt', 'ours\n');
      await _git(repo, ['commit', '-qam', 'ours']);
      await Process.run(
        'git',
        ['-c', 'user.email=t@e', '-c', 'user.name=T', 'merge', 'other'],
        workingDirectory: repo.path,
        environment: {
          'GIT_CONFIG_GLOBAL': '/dev/null',
          'GIT_CONFIG_NOSYSTEM': '1',
        },
      );

      final snapshot = await service.loadStatus(repo.path);
      final conflict = _file(snapshot, GitChangeGroup.conflicted, 'f1.txt');
      expect(conflict.statusCode, 'UU');
      final diff = await service.loadDiff(snapshot.repositoryRoot!, conflict);
      expect(diff.failed, isFalse);
      expect(diff.hunks, isNotEmpty);
    });

    test('a clean tree is ready with no files', () async {
      final clean = Directory('${temp.path}/clean')..createSync();
      await _git(clean, ['init', '-q']);
      _write(clean, 'a', 'a\n');
      await _git(clean, ['add', '.']);
      await _git(clean, ['commit', '-qm', 'a']);
      final snapshot = await service.loadStatus(clean.path);
      expect(snapshot.state, GitWorkingTreeState.ready);
      expect(snapshot.files, isEmpty);
    });

    test('reports non-repositories and missing directories', () async {
      final plain = Directory('${temp.path}/plain')..createSync();
      expect(
        (await service.loadStatus(plain.path)).state,
        GitWorkingTreeState.notRepository,
      );
      expect(
        (await service.loadStatus('${temp.path}/missing')).state,
        GitWorkingTreeState.missingDirectory,
      );
      // Inside `.git` git finds a repository but no work tree.
      expect(
        (await service.loadStatus('${repo.path}/.git')).state,
        GitWorkingTreeState.notRepository,
      );
    });

    test('a git that cannot run is not reported as a missing repo', () async {
      // macOS's /usr/bin/git refuses every command until the Xcode licence
      // is accepted.
      final bin = Directory('${temp.path}/bin')..createSync();
      final git = File('${bin.path}/git')
        ..writeAsStringSync(
          '#!/bin/sh\necho "You have not agreed to the Xcode license." >&2\n'
          'exit 69\n',
        );
      await Process.run('chmod', ['+x', git.path]);
      final broken = GitWorkingTreeService(
        _localRunner(
          home: temp.path,
          environment: {'PATH': '${bin.path}:/usr/bin:/bin'},
        ),
        markerFactory: () => _marker,
      );

      final snapshot = await broken.loadStatus(repo.path);
      expect(snapshot.state, GitWorkingTreeState.failed);
      expect(snapshot.exitCode, 69);
    });

    test('an untracked file named - shows its own content', () async {
      _write(repo, '-', 'dash one\ndash two\n');
      final snapshot = await service.loadStatus(repo.path);
      final file = _file(snapshot, GitChangeGroup.untracked, '-');

      final diff = await service.loadDiff(snapshot.repositoryRoot!, file);
      expect(diff.failed, isFalse);
      expect(diff.hunks.single.lines, ['+dash one', '+dash two']);

      final counts = await service.loadUntrackedCounts(
        snapshot.repositoryRoot!,
        ['-', 'untracked.txt'],
      );
      expect(counts['-'], const GitLineCounts(added: 2, removed: 0));
      expect(
        counts['untracked.txt'],
        const GitLineCounts(added: 2, removed: 0),
      );
    });

    test('an untracked symlink to a directory shows its target', () async {
      _write(repo, 'real dir/inner.txt', 'inside\n');
      Link('${repo.path}/dir link').createSync('real dir');
      final snapshot = await service.loadStatus(repo.path);
      final link = _file(snapshot, GitChangeGroup.untracked, 'dir link');

      final diff = await service.loadDiff(snapshot.repositoryRoot!, link);
      expect(diff.failed, isFalse);
      expect(diff.headerLines, contains('new file mode 120000'));
      expect(diff.hunks.single.lines, [
        '+real dir',
        r'\ No newline at end of file',
      ]);

      final counts = await service.loadUntrackedCounts(
        snapshot.repositoryRoot!,
        ['dir link'],
      );
      expect(counts['dir link'], const GitLineCounts(added: 1, removed: 0));
    });

    test('expands a tilde directory through HOME', () async {
      final snapshot = await service.loadStatus('~/repo');
      expect(snapshot.state, GitWorkingTreeState.ready);
      expect(snapshot.files, isNotEmpty);
    });

    test('caps output and marks the result as truncated', () async {
      for (var i = 0; i < 50; i++) {
        _write(repo, 'many/file_$i.txt', 'x\n');
      }
      _write(repo, 'f1.txt', List.filled(5000, 'line').join('\n'));
      final capped = GitWorkingTreeService(
        _capped(_localRunner(home: temp.path), 1200),
        markerFactory: () => _marker,
      );
      final snapshot = await capped.loadStatus(repo.path);
      expect(snapshot.state, GitWorkingTreeState.ready);
      expect(snapshot.truncated, isTrue);
      expect(snapshot.files, isNotEmpty);

      final diff = await capped.loadDiff(
        snapshot.repositoryRoot!,
        const GitChangedFile(
          path: 'f1.txt',
          group: GitChangeGroup.unstaged,
          kind: GitChangeKind.modified,
        ),
      );
      expect(diff.truncated, isTrue);
      expect(diff.failed, isFalse);
      expect(diff.hunks, isNotEmpty);
    });

    test('never runs a configured fsmonitor hook', () async {
      final ran = File('${temp.path}/fsmonitor-ran');
      final hook = File('${temp.path}/fsmonitor-hook')
        ..writeAsStringSync('#!/bin/sh\ntouch "${ran.path}"\nexit 1\n');
      await Process.run('chmod', ['+x', hook.path]);
      await _git(repo, ['config', 'core.fsmonitor', hook.path]);

      final snapshot = await service.loadStatus(repo.path);
      await service.loadTrackedCounts(snapshot, snapshot.files);
      await service.loadDiff(
        snapshot.repositoryRoot!,
        _file(snapshot, GitChangeGroup.unstaged, 'f1.txt'),
      );
      await service.loadDiff(
        snapshot.repositoryRoot!,
        _file(snapshot, GitChangeGroup.staged, 'st.txt'),
      );

      expect(snapshot.state, GitWorkingTreeState.ready);
      expect(ran.existsSync(), isFalse);
    });

    test('keeps the file list when line counts overflow the cap', () async {
      final big = Directory('${temp.path}/big')..createSync();
      await _git(big, ['init', '-q']);
      final names = [for (var i = 0; i < 60; i++) '${'n' * 180}_$i.txt'];
      for (final name in names) {
        _write(big, name, 'a\n');
      }
      await _git(big, ['add', '.']);
      await _git(big, ['commit', '-qm', 'base']);
      for (final name in names) {
        _write(big, name, 'a\nb\n');
      }
      await _git(big, ['add', '.']);
      for (final name in names) {
        _write(big, name, 'a\nb\nc\n');
      }

      final runner = _localRunner(home: temp.path);
      Future<GitWorkingTreeSnapshot> list() => GitWorkingTreeService(
        runner,
        markerFactory: () => _marker,
      ).loadStatus(big.path);
      final full = await runner(
        buildGitTrackedCountsScript(
          big.path,
          marker: _marker,
          diffs: gitDiffsToCount((await list()).files),
        ),
        maxBytes: kGitStatusMaxBytes,
        timeout: const Duration(seconds: 20),
      );
      expect(full.truncated, isFalse);
      final capped = GitWorkingTreeService(
        runner,
        backgroundRun: _capped(runner, full.stdout.length * 3 ~/ 4),
        markerFactory: () => _marker,
      );

      final snapshot = await capped.loadStatus(big.path);
      final counts = await capped.loadTrackedCounts(snapshot, snapshot.files);

      expect(snapshot.truncated, isFalse);
      expect(snapshot.files, hasLength(names.length * 2));
      for (final file in snapshot.filesIn(GitChangeGroup.unstaged)) {
        expect(counts[file.id], const GitLineCounts(added: 1, removed: 0));
      }
      final staged = [
        for (final file in snapshot.filesIn(GitChangeGroup.staged))
          counts[file.id],
      ];
      expect(staged.nonNulls, isNotEmpty);
      expect(staged, contains(isNull));
    });

    test('recognises an untrusted repository in any locale', () async {
      final localized = GitWorkingTreeService(
        _localRunner(
          home: temp.path,
          environment: const {
            'GIT_TEST_ASSUME_DIFFERENT_OWNER': '1',
            'LANGUAGE': 'de',
            'LANG': 'de_DE.UTF-8',
            'LC_ALL': 'de_DE.UTF-8',
          },
        ),
        markerFactory: () => _marker,
      );
      expect(
        (await localized.loadStatus(repo.path)).state,
        GitWorkingTreeState.unsafeRepository,
      );
    });

    for (final loginShell in [
      '/bin/sh',
      '/bin/bash',
      '/bin/zsh',
      '/bin/dash',
      '/bin/csh',
      '/bin/tcsh',
      '/usr/bin/fish',
      '/usr/local/bin/fish',
      '/opt/homebrew/bin/fish',
    ]) {
      test(
        'hostile file names stay inert under a $loginShell login shell',
        () async {
          final hostileRepo = Directory('${temp.path}/hostile')..createSync();
          await _git(hostileRepo, ['init', '-q']);
          for (final name in _hostileNames) {
            _write(hostileRepo, name, 'one\ntwo\n');
          }
          final shellService = GitWorkingTreeService(
            _localRunner(
              home: temp.path,
              loginShell: loginShell,
              workingDirectory: temp.path,
            ),
            markerFactory: () => _marker,
          );

          final snapshot = await shellService.loadStatus(hostileRepo.path);
          expect(snapshot.state, GitWorkingTreeState.ready);
          expect(
            snapshot.files.map((file) => file.path).toSet(),
            _hostileNames.toSet(),
          );
          final counts = await shellService.loadUntrackedCounts(
            snapshot.repositoryRoot!,
            _hostileNames,
          );
          for (final name in _hostileNames) {
            expect(counts[name], const GitLineCounts(added: 2, removed: 0));
            final diff = await shellService.loadDiff(
              snapshot.repositoryRoot!,
              _file(snapshot, GitChangeGroup.untracked, name),
            );
            expect(diff.failed, isFalse);
            expect(diff.hunks.single.lines, ['+one', '+two']);
          }
          final canaries = [
            for (final dir in [temp, hostileRepo])
              ...dir
                  .listSync()
                  .map(
                    (entity) => entity.uri.pathSegments.lastWhere(
                      (segment) => segment.isNotEmpty,
                    ),
                  )
                  .where((name) => name.startsWith('CANARY')),
          ];
          expect(canaries, isEmpty);
        },
        skip: File(loginShell).existsSync()
            ? false
            : '$loginShell is not installed',
      );
    }

    test('computes combined branch diff vs merge-base alongside uncommitted status', () async {
      final repo = Directory('${temp.path}/base-diff')..createSync();
      await _git(repo, ['init', '-q']);
      _write(repo, 'keep.txt', 'one\ntwo\n');
      _write(repo, 'move.txt', 'moved body\n');
      _write(repo, 'drop.txt', 'gone\n');
      await _git(repo, ['add', '.']);
      await _git(repo, ['commit', '-qm', 'base']);

      // Feature branch off main with committed + uncommitted + untracked edits.
      await _git(repo, ['checkout', '-qb', 'feat/work']);
      _write(repo, 'keep.txt', 'one\ntwo-committed\n');
      _write(repo, 'added.txt', 'brand new\n');
      await _git(repo, ['mv', 'move.txt', 'moved.txt']);
      await _git(repo, ['rm', '-q', 'drop.txt']);
      await _git(repo, ['add', 'keep.txt', 'added.txt']);
      await _git(repo, ['commit', '-qm', 'feature commit']);
      // Also advance main so merge-base differs from main tip.
      await _git(repo, ['checkout', '-q', 'main']);
      _write(repo, 'main-only.txt', 'on main\n');
      await _git(repo, ['add', 'main-only.txt']);
      await _git(repo, ['commit', '-qm', 'main advances']);
      await _git(repo, ['checkout', '-q', 'feat/work']);

      // Unstaged edit on already-committed file + untracked file.
      _write(repo, 'keep.txt', 'one\ntwo-committed\nthree-unstaged\n');
      _write(repo, 'scratch.txt', 'untracked\n');

      final snapshot = await service.loadStatus(repo.path);
      expect(snapshot.state, GitWorkingTreeState.ready);
      expect(snapshot.branch, 'feat/work');
      expect(snapshot.baseBranch, 'main');
      expect(snapshot.baseMergeBase, matches(RegExp(r'^[0-9a-f]{40,64}$')));
      expect(snapshot.baseBranchCandidates, contains('main'));
      expect(snapshot.baseBranchCandidates, isNot(contains('feat/work')));

      // Uncommitted list shows only unstaged + untracked.
      expect(
        [for (final f in snapshot.files) '${f.group.name}:${f.path}'],
        ['unstaged:keep.txt', 'untracked:scratch.txt'],
      );

      // Base-branch list shows combined branch changes + untracked, NOT main-only.txt.
      expect(
        [
          for (final f in snapshot.baseFiles)
            '${f.group.name}:${f.kind.name}:${f.path}',
        ],
        [
          'branch:added:added.txt',
          'branch:deleted:drop.txt',
          'branch:modified:keep.txt',
          'branch:renamed:moved.txt',
          'untracked:untracked:scratch.txt',
        ],
      );
      final keepBranch = snapshot.baseFiles.singleWhere(
        (f) => f.path == 'keep.txt',
      );
      final branchCounts = await service.loadTrackedCounts(
        snapshot,
        snapshot.baseFiles,
      );
      expect(
        {for (final f in snapshot.baseFiles) f.path: branchCounts[f.id]},
        {
          'added.txt': const GitLineCounts(added: 1, removed: 0),
          'drop.txt': const GitLineCounts(added: 0, removed: 1),
          'keep.txt': const GitLineCounts(added: 2, removed: 1),
          'moved.txt': const GitLineCounts(added: 0, removed: 0),
          'scratch.txt': null,
        },
      );
      final uncommittedCounts = await service.loadTrackedCounts(
        snapshot,
        snapshot.files,
      );
      expect(uncommittedCounts, {
        snapshot.files.first.id: const GitLineCounts(added: 1, removed: 0),
      });
      final movedBranch = snapshot.baseFiles.singleWhere(
        (f) => f.path == 'moved.txt',
      );
      expect(movedBranch.originalPath, 'move.txt');

      // Per-file diff for branch file combines committed + unstaged edits from merge-base.
      final diff = await service.loadDiff(
        snapshot.repositoryRoot!,
        keepBranch,
        baseCommit: snapshot.baseMergeBase,
      );
      expect(diff.failed, isFalse);
      expect(
        diff.hunks.single.lines,
        containsAllInOrder(['-two', '+two-committed', '+three-unstaged']),
      );

      // loadDiff refuses missing or invalid baseCommit for branch files.
      final rejected = await service.loadDiff(
        snapshot.repositoryRoot!,
        keepBranch,
        baseCommit: '--not-a-sha',
      );
      expect(rejected.failed, isTrue);
    });

    test('auto-detects worktree creation branch from reflog, monkeyssh-base, gh-merge-base, and upstream', () async {
      final repo = Directory('${temp.path}/detect-base')..createSync();
      await _git(repo, ['init', '-q']);
      _write(repo, 'app.txt', 'v1\n');
      await _git(repo, ['add', '.']);
      await _git(repo, ['commit', '-qm', 'init']);

      // Create a non-default release branch ahead of main.
      await _git(repo, ['checkout', '-qb', 'release-2.0']);
      _write(repo, 'release.txt', 'r2\n');
      await _git(repo, ['add', '.']);
      await _git(repo, ['commit', '-qm', 'release 2.0']);
      await _git(repo, ['checkout', '-q', 'main']);

      // 1. Worktree branched with --no-track off release-2.0 -> reflog detects release-2.0.
      final wtReflog = Directory('${temp.path}/wt-reflog');
      await _git(repo, [
        'worktree',
        'add',
        '--no-track',
        '-b',
        'feat/from-release',
        wtReflog.path,
        'release-2.0',
      ]);
      _write(wtReflog, 'feat.txt', 'hello\n');
      await _git(wtReflog, ['add', '.']);
      await _git(wtReflog, ['commit', '-qm', 'work']);

      final reflogSnap = await service.loadStatus(wtReflog.path);
      expect(reflogSnap.baseBranch, 'release-2.0');
      // Diff vs release-2.0 shows only feat.txt, NOT release.txt.
      expect(reflogSnap.baseFiles.map((f) => f.path), ['feat.txt']);

      // Explicit baseRef override compares against main instead (includes release.txt).
      final overrideSnap = await service.loadStatus(
        wtReflog.path,
        baseRef: 'main',
      );
      expect(overrideSnap.baseBranch, 'main');
      expect(
        overrideSnap.baseFiles.map((f) => f.path),
        containsAll(['feat.txt', 'release.txt']),
      );

      // 2. gh-merge-base overrides reflog detection.
      await _git(wtReflog, [
        'config',
        'branch.feat/from-release.gh-merge-base',
        'main',
      ]);
      final ghSnap = await service.loadStatus(wtReflog.path);
      expect(ghSnap.baseBranch, 'main');

      // 3. Worktree created from a raw commit SHA with monkeyssh-base marker
      // detects release-2.0 from the marker.
      final relSha = (await Process.run('git', [
        'rev-parse',
        'release-2.0',
      ], workingDirectory: repo.path)).stdout.toString().trim();
      final wtMarker = Directory('${temp.path}/wt-marker');
      await _git(repo, [
        'worktree',
        'add',
        '-b',
        'feat/from-sha',
        wtMarker.path,
        relSha,
      ]);
      final gitDir = (await Process.run('git', [
        'rev-parse',
        '--absolute-git-dir',
      ], workingDirectory: wtMarker.path)).stdout.toString().trim();
      File('$gitDir/monkeyssh-base').writeAsStringSync('release-2.0\n');
      final markerSnap = await service.loadStatus(wtMarker.path);
      expect(markerSnap.baseBranch, 'release-2.0');
    });

    test('handles unrelated base branch history cleanly', () async {
      final repo = Directory('${temp.path}/orphan')..createSync();
      await _git(repo, ['init', '-q']);
      _write(repo, 'a.txt', 'a\n');
      await _git(repo, ['add', '.']);
      await _git(repo, ['commit', '-qm', 'main']);
      await _git(repo, ['checkout', '--orphan', 'docs-orphan']);
      await _git(repo, ['rm', '-rfq', '.']);
      _write(repo, 'doc.txt', 'doc\n');
      await _git(repo, ['add', '.']);
      await _git(repo, ['commit', '-qm', 'orphan']);

      final snap = await service.loadStatus(repo.path, baseRef: 'main');
      expect(snap.state, GitWorkingTreeState.ready);
      expect(snap.baseBranch, 'main');
      expect(snap.baseMergeBase, isNull);
      expect(snap.baseFiles, isEmpty);
      expect(snap.baseError, GitBaseComparisonError.noCommonHistory);
    });

    test(
      'skips same-named remote in creation reflog for tracked feature branches',
      () async {
        final bare = Directory('${temp.path}/origin-pushed.git')..createSync();
        await _git(bare, ['init', '--bare', '-q']);

        final seed = Directory('${temp.path}/seed-pushed')..createSync();
        await _git(seed, ['init', '-q']);
        _write(seed, 'app.txt', 'v1\n');
        await _git(seed, ['add', '.']);
        await _git(seed, ['commit', '-qm', 'init']);
        await _git(seed, ['remote', 'add', 'origin', bare.path]);
        await _git(seed, ['push', '-qu', 'origin', 'main']);

        await _git(seed, ['checkout', '-qb', 'feat/pushed']);
        _write(seed, 'feature.txt', 'committed on feature\n');
        await _git(seed, ['add', 'feature.txt']);
        await _git(seed, ['commit', '-qm', 'add feature']);
        await _git(seed, ['push', '-qu', 'origin', 'feat/pushed']);

        // Clone fresh and check out the tracked feature branch from origin/feat/pushed.
        final clone = Directory('${temp.path}/clone-pushed');
        await _git(temp, ['clone', '-q', bare.path, clone.path]);
        await _git(clone, ['checkout', '-q', '--track', 'origin/feat/pushed']);

        final snap = await service.loadStatus(clone.path);
        expect(snap.state, GitWorkingTreeState.ready);
        expect(snap.branch, 'feat/pushed');
        expect(snap.baseBranch, 'origin/main');
        expect(
          [for (final f in snap.baseFiles) '${f.group.name}:${f.path}'],
          ['branch:feature.txt'],
        );
      },
    );

    test(
      'reports missing explicit baseRef while keeping uncommitted status',
      () async {
        final repo = Directory('${temp.path}/missing-base')..createSync();
        await _git(repo, ['init', '-q']);
        _write(repo, 'app.txt', 'v1\n');
        await _git(repo, ['add', '.']);
        await _git(repo, ['commit', '-qm', 'init']);
        _write(repo, 'app.txt', 'v2\n');

        final snap = await service.loadStatus(
          repo.path,
          baseRef: 'origin/does-not-exist',
        );
        expect(snap.state, GitWorkingTreeState.ready);
        expect(snap.baseBranch, 'origin/does-not-exist');
        expect(snap.baseMergeBase, isNull);
        expect(snap.baseError, GitBaseComparisonError.refNotFound);
        expect([for (final f in snap.files) f.path], ['app.txt']);
      },
    );

    test(
      'preserves qualified refs/heads base ref when a same-named tag exists',
      () async {
        final repo = Directory('${temp.path}/qualified-ref')..createSync();
        await _git(repo, ['init', '-q']);
        _write(repo, 'app.txt', 'v1\n');
        await _git(repo, ['add', '.']);
        await _git(repo, ['commit', '-qm', 'base']);
        // Tag "release" points at the old base commit.
        await _git(repo, ['tag', 'release']);

        // Branch "release" moves forward with release.txt.
        await _git(repo, ['checkout', '-qb', 'release']);
        _write(repo, 'release.txt', 'on release branch\n');
        await _git(repo, ['add', 'release.txt']);
        await _git(repo, ['commit', '-qm', 'release commit']);

        // Branch off the qualified refs/heads/release and add feature.txt.
        await _git(repo, [
          'checkout',
          '-qb',
          'feat/qualified',
          'refs/heads/release',
        ]);
        _write(repo, 'feature.txt', 'on feature\n');
        await _git(repo, ['add', 'feature.txt']);
        await _git(repo, ['commit', '-qm', 'feature commit']);

        final snap = await service.loadStatus(repo.path);
        expect(snap.baseBranch, 'refs/heads/release');
        // Compares against the branch (so only feature.txt changed, not release.txt).
        expect(
          [for (final f in snap.baseFiles) '${f.group.name}:${f.path}'],
          ['branch:feature.txt'],
        );
      },
    );
  }, skip: Platform.isWindows ? 'Needs /bin/sh and git' : false);

  group('base branch helpers', () {
    test('validateGitBaseRef rejects options, blanks, and control chars', () {
      expect(validateGitBaseRef('origin/main'), 'origin/main');
      expect(validateGitBaseRef(' release/2.0 '), 'release/2.0');
      expect(validateGitBaseRef(''), isNull);
      expect(validateGitBaseRef('   '), isNull);
      expect(validateGitBaseRef('--all'), isNull);
      expect(validateGitBaseRef('main;rm'), 'main;rm');
      expect(validateGitBaseRef('main\nfoo'), isNull);
      expect(validateGitBaseRef('main foo'), isNull);
    });

    test('parseGitBaseBranchCandidates filters HEAD and current branch', () {
      expect(
        parseGitBaseBranchCandidates(
          'origin/HEAD\nHEAD\nfeat/x\nmain\norigin/main\nmain\ndevelop\n',
          currentBranch: 'feat/x',
          activeBaseBranch: 'origin/main',
        ),
        ['origin/main', 'main', 'develop'],
      );
    });

    test('parseGitDiffRawZ reads modified, renamed, submodule, and truncation', () {
      const oid = '0000000000000000000000000000000000000000';
      final parsed = parseGitDiffRawZ(
        [
          ':100644 100644 $oid $oid M',
          'lib/a.dart',
          ':100644 100644 $oid $oid R100',
          'old.dart',
          'new.dart',
          ':160000 160000 $oid $oid M',
          'third_party/sub',
          ':000000 000000 $oid $oid U',
          'conflict.dart',
          '',
        ].join('\u0000'),
      );
      expect(parsed.truncated, isFalse);
      expect(
        [
          for (final f in parsed.files)
            '${f.kind.name}:${f.path}:${f.originalPath ?? ""}:${f.isSubmodule}',
        ],
        [
          'modified:lib/a.dart::false',
          'renamed:new.dart:old.dart:false',
          'modified:third_party/sub::true',
        ],
      );
    });

    test('buildGitHunkPrompt names base branch for branch changes', () {
      const file = GitChangedFile(
        path: 'lib/app.dart',
        group: GitChangeGroup.branch,
        kind: GitChangeKind.modified,
      );
      final hunk = GitDiffHunk(
        header: '@@ -1,1 +1,1 @@',
        lines: const ['-a', '+b'],
      );
      final prompt = buildGitHunkPrompt(
        file: file,
        hunk: hunk,
        baseBranch: 'origin/main',
      );
      expect(
        prompt,
        startsWith(
          'About this hunk in lib/app.dart (a change vs origin/main in the '
          'working tree):',
        ),
      );
    });

    test('parseGitWorkingTreeOutput propagates base diff failure and truncation', () {
      const marker = 'M';
      const mergeBase = '0123456789abcdef0123456789abcdef01234567';

      // Nonzero base-raw-exit reports diffFailed while keeping uncommitted files.
      final failedOut = [
        '$marker:root\n/repo',
        '$marker:status\n# branch.head feat/x\u00001 .M N... 100644 100644 100644 1 2 a.dart\u0000',
        '$marker:status-exit:0',
        '$marker:base-ref\norigin/main',
        '$marker:base-oid\n$mergeBase',
        '$marker:base-refs\norigin/main',
        '$marker:base-raw\n',
        '$marker:base-raw-exit:128',
      ].join('\n');
      final failed = parseGitWorkingTreeOutput(
        failedOut,
        marker: marker,
        outputTruncated: false,
        refreshedAt: DateTime(2026),
      );
      expect(failed.state, GitWorkingTreeState.ready);
      expect(failed.baseError, GitBaseComparisonError.diffFailed);
      expect(failed.baseExitCode, 128);
      expect(failed.baseFiles, isEmpty);
      expect([for (final f in failed.files) f.path], ['a.dart']);

      // Porcelain truncation (capped untracked files) marks baseTruncated true.
      final cappedUntrackedOut = [
        '$marker:root\n/repo',
        '$marker:status\n# branch.head feat/x\u0000? u1.txt\u0000? u2.txt\u0000? u3.txt\u0000',
        '$marker:status-exit:0',
        '$marker:base-ref\norigin/main',
        '$marker:base-oid\n$mergeBase',
        '$marker:base-refs\norigin/main',
        '$marker:base-raw\n',
        '$marker:base-raw-exit:0',
      ].join('\n');
      final capped = parseGitWorkingTreeOutput(
        cappedUntrackedOut,
        marker: marker,
        outputTruncated: false,
        refreshedAt: DateTime(2026),
        maxEntries: 2,
      );
      expect(capped.truncated, isTrue);
      expect(capped.baseTruncated, isTrue);
      expect(capped.baseFiles.length, 2);

      // Output truncated after base metadata before first complete base-raw entry.
      final cutBeforeBaseRaw = [
        '$marker:root\n/repo',
        '$marker:status\n# branch.head feat/x\u0000',
        '$marker:status-exit:0',
        '$marker:base-ref\norigin/main',
        '$marker:base-oid\n$mergeBase',
        '$marker:base-refs\norigin/main',
        '$marker:base-raw\n:100644 100644',
      ].join('\n');
      final cut = parseGitWorkingTreeOutput(
        cutBeforeBaseRaw,
        marker: marker,
        outputTruncated: true,
        refreshedAt: DateTime(2026),
      );
      expect(cut.baseError, isNull);
      expect(cut.baseFiles, isEmpty);
      expect(cut.baseTruncated, isTrue);

      // Output truncated after base-ref before base-oid completes is truncated,
      // not noCommonHistory.
      final cutBeforeBaseOid = [
        '$marker:root\n/repo',
        '$marker:status\n# branch.head feat/x\u0000',
        '$marker:status-exit:0',
        '$marker:base-ref\norigin/main',
        '$marker:base-oid\n0123456',
      ].join('\n');
      final cutOid = parseGitWorkingTreeOutput(
        cutBeforeBaseOid,
        marker: marker,
        outputTruncated: true,
        refreshedAt: DateTime(2026),
      );
      expect(cutOid.baseMergeBase, isNull);
      expect(cutOid.baseError, isNull);
      expect(cutOid.baseTruncated, isTrue);
    });
  });
}
