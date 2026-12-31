import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/domain/services/remote_file_service.dart';
import 'package:monkeyssh/presentation/models/app_platform_file.dart';
import 'package:monkeyssh/presentation/screens/sftp_batch_operations.dart';
import 'package:monkeyssh/presentation/screens/sftp_browser_logic.dart';
import 'package:path/path.dart' as p;

import '../../helpers/distant_sftp.dart';
import '../../helpers/in_memory_sftp.dart';
import '../../helpers/sftp_folder_server.dart';
import '../../helpers/slow_sftp_server.dart';

const _mib = 1024 * 1024;

RemoteFileSelection _file(String remotePath, {int? size}) =>
    RemoteFileSelection(
      remotePath: remotePath,
      displayName: p.posix.basename(remotePath),
      sizeBytes: size,
    );

/// Every result as text, for comparing whole reports.
List<String> _results(SftpBatchReport report) => [
  for (final result in report.results)
    '${result.name}: ${result.outcome.name} ${result.detail ?? ''}'.trim(),
];

/// Watches that [progress] stays between 0 and 1 and never goes back.
void _expectSteadyProgress(SftpBatchProgress progress) {
  var fraction = 0.0;
  var index = 0;
  progress.addListener(() {
    expect(progress.fraction, inInclusiveRange(fraction, 1));
    expect(progress.index, inInclusiveRange(index, progress.total));
    fraction = progress.fraction;
    index = progress.index;
  });
}

/// Runs [items] through a batch whose steps only wait for their gate.
class _GatedBatch {
  _GatedBatch(
    List<String> items, {
    int width = 16,
    int? Function(String item, int index)? sizeOf,
    bool stopOnFailure = false,
  }) : progress = SftpBatchProgress(verb: 'Copying', total: items.length) {
    _expectSteadyProgress(progress);
    report = runSftpBatch<String>(
      items: items,
      nameOf: (item) => item,
      progress: progress,
      width: width,
      retryRefused: true,
      sizeOf: sizeOf,
      stopOnFailure: stopOnFailure,
      run: (item, index) async {
        started.add(item);
        running.add(item);
        try {
          await (gates[item] = Completer<void>()).future;
        } finally {
          running.remove(item);
        }
      },
    );
  }

  final SftpBatchProgress progress;
  late final Future<SftpBatchReport> report;
  final started = <String>[];
  final running = <String>[];
  final gates = <String, Completer<void>>{};

  Future<void> finish(String item, [Object? error]) async {
    error == null ? gates[item]!.complete() : gates[item]!.completeError(error);
    await pumpEventQueue();
  }

  Future<SftpBatchReport> finishAll() async {
    while (running.isNotEmpty) {
      await finish(running.first);
    }
    return report;
  }
}

final _refusal = SftpStatusError(SftpStatusCode.failure, 'Failure');

/// File names as macOS compares them: neither case nor the encoding of an
/// accented letter matters, nor characters nobody can see.
String _foldLikeMacOs(String path) => path
    .toLowerCase()
    .replaceAll('e\u0301', '\u00e9')
    .replaceAll('\u200d', '')
    .replaceAll('\u212a', 'k');

/// Lets time pass until [work] is done and returns how much that was.
Duration _timeFor(Future<void> Function() work) => fakeAsync((clock) {
  Duration? took;
  unawaited(work().then((_) => took = clock.elapsed));
  clock.elapse(const Duration(minutes: 5));
  return took!;
});

/// Registers tests of batches that work on several files at once.
void registerPresentationScreensSftpBatchPoolTests() {
  group('a batch that works on several files at once', () {
    test('waits for one round trip where it waited for sixteen', () {
      Duration delete({required int width}) => fakeAsync((clock) {
        final host = InMemorySftpClient();
        final files = [for (var i = 0; i < 100; i++) '/home/demo/$i.txt'];
        for (final file in files) {
          host.writeFile(file, const []);
        }
        final sftp = DistantSftpClient(
          host,
          roundTrip: const Duration(milliseconds: 100),
        );
        Duration? took;
        unawaited(
          runSftpBatch<String>(
            items: files,
            nameOf: (file) => file,
            progress: SftpBatchProgress(verb: 'Deleting', total: files.length),
            width: width,
            run: (file, _) => sftp.remove(file),
          ).then((report) {
            expect(report.allDone, isTrue);
            took = clock.elapsed;
          }),
        );
        clock.elapse(const Duration(minutes: 1));
        expect(host.files, isEmpty);
        expect(sftp.requests, 100);
        return took!;
      });

      expect(delete(width: 1), const Duration(milliseconds: 100 * 100));
      expect(delete(width: 16), const Duration(milliseconds: 7 * 100));
    });

    test('starts files in order and reports them in order', () async {
      final batch = _GatedBatch(['a', 'b', 'c', 'd'], width: 2);
      await pumpEventQueue();
      expect(batch.running, ['a', 'b']);

      await batch.finish('b');
      expect(batch.running, ['a', 'c']);
      await batch.finish('c', TimeoutException('slow'));
      await batch.finish('a', const SftpBatchItemSkipped('Not needed'));
      final report = await batch.finishAll();

      expect(batch.started, ['a', 'b', 'c', 'd']);
      expect(_results(report), [
        'a: skipped Not needed',
        'b: done',
        'c: failed Timed out',
        'd: done',
      ]);
      expect(report.firstError, isA<TimeoutException>());
    });

    test('keeps to 2 MiB at once, and large files to themselves', () async {
      final sizes = <String, int?>{
        for (var i = 0; i < 10; i++) 'mib$i': _mib,
        'huge': 500 * _mib,
        'unknown': null,
        for (var i = 0; i < 20; i++) 'small$i': 2048,
      };
      final batch = _GatedBatch(
        sizes.keys.toList(),
        sizeOf: (item, _) => sizes[item],
      );
      await pumpEventQueue();
      expect(batch.running, ['mib0', 'mib1']);

      while (batch.running.isNotEmpty && batch.running.first != 'huge') {
        expect(batch.running, isNot(contains('huge')));
        await batch.finish(batch.running.first);
      }
      expect(batch.running, ['huge']);
      await batch.finish('huge');
      expect(batch.running, ['unknown']);
      await batch.finish('unknown');
      expect(batch.running, [for (var i = 0; i < 16; i++) 'small$i']);
      expect((await batch.finishAll()).allDone, isTrue);
    });

    test('Cancel lets running files end and starts no more', () async {
      final batch = _GatedBatch(['a', 'b', 'c', 'd', 'e'], width: 3);
      await pumpEventQueue();
      batch.progress.cancel();
      await batch.finish('b');
      await batch.finish('a', const SftpBatchCancelledException());
      await batch.finish('c', const SftpBatchItemFailure('Left a copy'));
      final report = await batch.report;

      expect(batch.started, ['a', 'b', 'c']);
      expect(report.cancelled, isTrue);
      expect(_results(report), [
        'a: skipped Cancelled',
        'b: done',
        'c: failed Left a copy',
        'd: skipped Cancelled',
        'e: skipped Cancelled',
      ]);
      // An interrupted file is not progress.
      expect(batch.progress.index, 2);
      expect(batch.progress.fraction, closeTo(2 / 5, 0.001));
    });

    test('a failure that stops the batch lets running files end', () async {
      final batch = _GatedBatch(
        ['a', 'b', 'c', 'd'],
        width: 2,
        stopOnFailure: true,
      );
      await pumpEventQueue();
      await batch.finish('b', SftpAbortError('SFTP channel closed'));
      expect(batch.running, ['a']);
      final report = await batch.finishAll();

      expect(report.cancelled, isFalse);
      expect(report.firstError, isA<SftpAbortError>());
      expect(_results(report), [
        'a: done',
        'b: failed Connection lost',
        'c: skipped Not attempted',
        'd: skipped Not attempted',
      ]);
    });

    test('files refused beside others are tried again one by one', () async {
      final items = [for (var i = 0; i < 16; i++) '$i'];
      final batch = _GatedBatch(items, width: 8);
      await pumpEventQueue();
      for (final item in ['1', '3', '4', '6', '7']) {
        await batch.finish(item, _refusal);
      }
      // Nothing new starts, and the first try is not reported.
      expect(batch.running, ['0', '2', '5']);
      expect(batch.progress.index, 0);
      for (final item in ['0', '2', '5']) {
        await batch.finish(item);
      }

      expect(batch.running, ['1']);
      await batch.finish('1', _refusal);
      for (final item in ['3', '4', '6', '7']) {
        expect(batch.running, [item]);
        await batch.finish(item);
      }
      // Second tries worked, so half as many run at once, however many of
      // the first eight were refused.
      expect(batch.running, ['8', '9', '10', '11']);
      final report = await batch.finishAll();
      expect(batch.started, hasLength(16 + 5));
      expect(_results(report), [
        for (final item in items)
          if (item == '1') '1: failed The server refused it' else '$item: done',
      ]);
    });

    test(
      'files that never overlap cannot benefit from a serial retry',
      () async {
        final batch = _GatedBatch(['a', 'b'], sizeOf: (_, _) => 3 * _mib ~/ 2);
        await pumpEventQueue();
        await batch.finish('a', _refusal);
        expect(batch.started, ['a', 'b']);
        await batch.finish('b', _refusal);
        expect((await batch.report).doneCount, 0);
        expect(batch.started, ['a', 'b']);
      },
    );

    test('a delete is never retried, even after a generic refusal', () async {
      final progress = SftpBatchProgress(verb: 'Deleting', total: 2);
      final attempts = <String>[];
      final report = await runSftpBatch<String>(
        items: ['a', 'b'],
        nameOf: (name) => name,
        progress: progress,
        width: 16,
        run: (name, _) async {
          attempts.add(name);
          if (name == 'a') return Future<void>.error(_refusal);
        },
      );
      expect(attempts, ['a', 'b']);
      expect(_results(report), ['a: failed The server refused it', 'b: done']);
    });

    test('cancelling in a start listener prevents the operation', () async {
      final progress = SftpBatchProgress(verb: 'Deleting', total: 2);
      progress.addListener(progress.cancel);
      final attempts = <String>[];
      final report = await runSftpBatch<String>(
        items: ['a', 'b'],
        nameOf: (name) => name,
        progress: progress,
        width: 16,
        run: (name, _) async {
          attempts.add(name);
        },
      );
      expect(attempts, isEmpty);
      expect(report.cancelled, isTrue);
      expect(progress.runningCount, 0);
    });

    test('a file refused by itself is not tried again', () async {
      final batch = _GatedBatch(['a']);
      await pumpEventQueue();
      await batch.finish('a', _refusal);
      expect(_results(await batch.report), ['a: failed The server refused it']);
      expect(batch.started, ['a']);
    });

    test('Cancel and a failure both end the wait for a second try', () async {
      final cancelled = _GatedBatch(['a', 'b'], width: 2);
      await pumpEventQueue();
      await cancelled.finish('b', _refusal);
      cancelled.progress.cancel();
      expect(_results(await cancelled.finishAll()), [
        'a: done',
        'b: skipped Cancelled',
      ]);

      expect(cancelled.progress.runningCount, 0);
      final stopped = _GatedBatch(['a', 'b'], width: 2, stopOnFailure: true);
      await pumpEventQueue();
      await stopped.finish('b', _refusal);
      await stopped.finish('a', TimeoutException('slow'));
      expect(_results(await stopped.report), [
        'a: failed Timed out',
        'b: skipped Not attempted',
      ]);
    });

    testWidgets('the bar counts finished files and names a running one', (
      tester,
    ) async {
      final progress = SftpBatchProgress(verb: 'Deleting', total: 20);
      addTearDown(progress.dispose);
      for (var i = 0; i < 16; i++) {
        progress.start(i, 'f$i.txt');
      }
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            bottomNavigationBar: SftpBatchProgressBar(progress: progress),
          ),
        ),
      );
      expect(find.text('deleting 1 of 20'), findsOneWidget);
      expect(find.text('f0.txt and 15 more'), findsOneWidget);
      expect(
        tester.getSemantics(find.byType(LinearProgressIndicator)).label,
        'Deleting 1 of 20',
      );

      progress
        ..end(3)
        ..end(0);
      await tester.pump();
      expect(find.text('deleting 3 of 20'), findsOneWidget);
      expect(find.text('f1.txt and 13 more'), findsOneWidget);
      expect(progress.fraction, closeTo(2 / 20, 0.001));

      for (var i = 1; i < 20; i++) {
        if (i >= 16) progress.start(i, 'f$i.txt');
        if (i != 3) progress.end(i);
      }
      await tester.pump();
      expect(find.text('deleting 20 of 20'), findsOneWidget);
      expect(progress.fraction, 1);
    });

    test('progress adds up the bytes of all running files', () {
      final progress = SftpBatchProgress(verb: 'Downloading', total: 4)
        ..start(0, 'a', totalBytes: 100)
        ..start(1, 'b', totalBytes: 200)
        ..updateBytes(50, index: 0)
        ..updateBytes(50, index: 1);
      expect(progress.fraction, closeTo(0.75 / 4, 0.001));
      // A second try starts from nothing, but the bar does not go back.
      progress.start(1, 'b', totalBytes: 200);
      expect(progress.fraction, closeTo(0.75 / 4, 0.001));
      progress
        ..end(1)
        ..updateBytes(200, index: 1);
      expect(progress.fraction, closeTo(1.5 / 4, 0.001));
    });
  });

  group('downloadSftpFiles', () {
    late Directory folder;

    setUp(() {
      folder = Directory.systemTemp.createTempSync('sftp-download-');
      addTearDown(() => folder.deleteSync(recursive: true));
    });

    Future<(SftpBatchReport, List<SftpDownloadedFile>)> download(
      SftpClient sftp,
      List<RemoteFileSelection> files, {
      SftpBatchProgress? progress,
    }) => downloadSftpFiles(
      sftp: sftp,
      service: const RemoteFileService(),
      files: files,
      nameOf: (file) => file.remotePath,
      folder: folder,
      progress:
          progress ??
          SftpBatchProgress(verb: 'Downloading', total: files.length),
    );

    Iterable<String> localNames() =>
        folder.listSync().map((entry) => p.basename(entry.path));

    test(
      'gives same-named files that arrive together their own names',
      () async {
        final host = InMemorySftpClient();
        const paths = ['/a/x.txt', '/b/x.txt', '/c/X.txt', '/d/x.txt'];
        for (final path in paths) {
          host.writeFile(path, path.codeUnits);
        }
        final sftp = DistantSftpClient(host);
        final (report, saved) = await download(sftp, [
          for (final path in paths) _file(path, size: path.length),
        ]);

        expect(report.allDone, isTrue);
        expect(sftp.mostOpenFiles, 4);
        expect(saved.map((entry) => entry.index), [0, 1, 2, 3]);
        expect([
          for (final entry in saved) entry.file.readAsStringSync(),
        ], paths);
        expect(localNames(), hasLength(4));
      },
    );

    test('goes on with fewer at a time when the server has no more file '
        'handles', () async {
      final host = InMemorySftpClient();
      final files = <RemoteFileSelection>[];
      for (var i = 0; i < 40; i++) {
        host.writeFile('/srv/$i.txt', [i]);
        files.add(_file('/srv/$i.txt', size: 1));
      }
      final sftp = DistantSftpClient(host)..maxOpenFiles = 3;
      final progress = SftpBatchProgress(verb: 'Downloading', total: 40);
      _expectSteadyProgress(progress);
      final mostRunning = <int, int>{};
      progress.addListener(() {
        final group = switch (progress.index) {
          < 16 => 16,
          < 24 => 8,
          < 28 => 4,
          _ => 2,
        };
        mostRunning[group] = max(
          mostRunning[group] ?? 0,
          progress.runningCount,
        );
      });
      final (report, saved) = await download(sftp, files, progress: progress);

      expect(report.allDone, isTrue);
      // Half as many after each group with refused files, and two at a time
      // from the 29th file to the last.
      expect(mostRunning, {16: 16, 8: 8, 4: 4, 2: 2});
      expect(
        [for (final entry in saved) entry.file.readAsBytesSync().single],
        [for (var i = 0; i < 40; i++) i],
      );
      expect(sftp.openFiles, 0);
      // Four requests for each file and some refused ones: 13 of the first
      // 16 files, 5 of the next 8 and 1 of the next 4.
      expect(sftp.requests, inInclusiveRange(40 * 4, 40 * 4 + 24));
    });

    test('a dropped connection reports every file and leaves no partial '
        'one', () async {
      final host = InMemorySftpClient();
      final files = <RemoteFileSelection>[];
      for (var i = 0; i < 40; i++) {
        host.writeFile('/srv/$i.txt', List.filled(5000, i));
        files.add(_file('/srv/$i.txt', size: 5000));
      }
      final sftp = DistantSftpClient(host);
      sftp.onRequest = (requests) {
        // In the middle of the second sixteen files.
        if (requests == 16 * 8 + 60) sftp.drop();
      };
      final (report, saved) = await download(
        sftp,
        files,
      ).timeout(const Duration(seconds: 20));

      expect(report.results, hasLength(40));
      expect(report.cancelled, isFalse);
      expect(report.firstError, isA<SftpAbortError>());
      expect(report.doneCount, inInclusiveRange(16, 31));
      expect(saved, hasLength(report.doneCount));
      for (final entry in saved) {
        expect(report.results[entry.index].outcome, SftpBatchOutcome.done);
        expect(entry.file.readAsBytesSync(), List.filled(5000, entry.index));
      }
      expect(
        localNames(),
        unorderedEquals([for (final e in saved) p.basename(e.file.path)]),
      );
    });
  });

  group('a request that changes the server', () {
    final paths = [for (var i = 0; i < 40; i++) '/a/$i.txt'];

    /// Deletes or moves [paths], with [disturb] called before each request,
    /// and checks that every result agrees with what is on the host.
    Future<SftpBatchReport> run(
      void Function(int requests, DistantSftpClient, SftpBatchProgress)
      disturb, {
      required bool deletes,
    }) async {
      final host = InMemorySftpClient()..directories.addAll(['/a', '/to']);
      for (final path in paths) {
        host.writeFile(path, utf8.encode(path));
      }
      final sftp = DistantSftpClient(host);
      final progress = SftpBatchProgress(verb: '', total: paths.length);
      sftp.onRequest = (requests) => disturb(requests, sftp, progress);
      final files = [for (final path in paths) _file(path)];
      final report = await (deletes
          ? deleteSftpFiles(sftp: sftp, files: files, progress: progress)
          : moveSftpFiles(
              sftp: sftp,
              files: files,
              destination: '/to',
              progress: progress,
            ));
      // Requests that had arrived before the connection was lost.
      await pumpEventQueue();
      final mayBe = deletes
          ? 'Connection lost. It may be deleted already'
          : 'Connection lost. It may be moved already';
      var unsure = 0;
      for (final (index, result) in report.results.indexed) {
        final gone = !host.files.containsKey(paths[index]);
        final reason = '${result.name}: ${result.outcome} ${result.detail}';
        switch (result.outcome) {
          case SftpBatchOutcome.done:
            expect(gone, isTrue, reason: reason);
          case SftpBatchOutcome.skipped:
            expect(gone, isFalse, reason: reason);
          case SftpBatchOutcome.failed:
            expect(result.detail, anyOf(mayBe, 'Connection lost'));
            if (gone) expect(result.detail, mayBe);
            unsure++;
        }
        if (gone && !deletes) {
          expect(host.files, contains('/to/${result.name}'));
        }
      }
      expect(unsure, lessThanOrEqualTo(sftpBatchWidth));
      return report;
    }

    for (final deletes in [true, false]) {
      final what = deletes ? 'delete' : 'move';
      test('a lost connection stops a $what and says what is not '
          'known', () async {
        var unsure = 0;
        for (var dropAt = 1; dropAt <= (deletes ? 40 : 80); dropAt++) {
          final report = await run(deletes: deletes, (requests, sftp, _) {
            if (requests == dropAt) sftp.drop();
          });
          expect(report.firstError, isA<SftpAbortError>());
          expect(report.unanswered, isTrue);
          unsure += report.results
              .where((r) => r.detail?.contains('may be') ?? false)
              .length;
        }
        expect(unsure, isPositive);
      });

      test('a cancelled $what tells exactly what was done', () async {
        for (var at = 1; at <= (deletes ? 40 : 80); at++) {
          late int sent;
          final report = await run(deletes: deletes, (requests, _, progress) {
            if (requests == at) progress.cancel();
            sent = requests;
          });
          // One step for each file under way, and no new file.
          expect(sent, lessThan(at + sftpBatchWidth));
          expect(report.firstError, isNull);
          expect(
            report.results.map((r) => r.outcome),
            isNot(contains(SftpBatchOutcome.failed)),
          );
        }
      });
    }

    test('a refused delete keeps its reason', () async {
      final host = InMemorySftpClient()..writeFile('/a/x', [1]);
      final sftp = DistantSftpClient(host)..failures['/a/x'] = _refusal;
      final report = await deleteSftpFiles(
        sftp: sftp,
        files: [_file('/a/x')],
        progress: SftpBatchProgress(verb: 'Deleting', total: 1),
      );
      expect(_results(report), ['x: failed The server refused it']);
      expect(report.firstError, same(_refusal));
      expect(report.unanswered, isFalse);
    });

    test('an answer that confirms nothing leaves it open', () async {
      final host = InMemorySftpClient()
        ..directories.addAll(['/a', '/to'])
        ..writeFile('/a/x', [1]);
      final sftp = DistantSftpClient(host)
        ..failures['/a/x'] = SftpError('Unconfirmed SFTP operation');
      final deleted = await deleteSftpFiles(
        sftp: sftp,
        files: [_file('/a/x')],
        progress: SftpBatchProgress(verb: 'Deleting', total: 1),
      );
      expect(_results(deleted), [
        'x: failed Failed. It may be deleted already',
      ]);
      final moved = await moveSftpFiles(
        sftp: sftp,
        files: [_file('/a/x')],
        destination: '/to',
        progress: SftpBatchProgress(verb: 'Moving', total: 1),
      );
      expect(_results(moved), ['x: failed Failed. It may be moved already']);
    });

    test('the next item stays untouched if cleanup closes the client', () {
      fakeAsync((clock) {
        final server = SftpFolderServer([]);
        clock.elapse(const Duration(seconds: 1));
        final started = <String>[];
        SftpBatchReport? report;
        unawaited(
          runSftpBatch<String>(
            items: ['a', 'b'],
            nameOf: (item) => item,
            progress: SftpBatchProgress(verb: 'Uploading', total: 2),
            sftp: server.sftp,
            run: (item, _) async {
              started.add(item);
              server.sftp.close().ignore();
            },
          ).then((value) => report = value),
        );
        clock.elapse(const Duration(seconds: 1));
        expect(started, ['a']);
        expect(_results(report!), ['a: done', 'b: skipped Not attempted']);
        expect(report!.firstError, isA<SftpAbortError>());
        expect(report!.unanswered, isTrue);
      });
    });

    test('a server that breaks the protocol ends the batch', () {
      void check(Uint8List reply) => fakeAsync((clock) {
        final server = SftpFolderServer([])..removeReply = reply;
        SftpBatchReport? report;
        unawaited(
          deleteSftpFiles(
            sftp: server.sftp,
            files: [for (final path in paths) _file(path)],
            progress: SftpBatchProgress(verb: 'Deleting', total: paths.length),
          ).then((value) => report = value),
        );
        clock.elapse(const Duration(minutes: 5));
        expect(server.removes, sftpBatchWidth);
        expect(report!.unanswered, isTrue);
        expect(report!.results.map((result) => result.detail), [
          for (var i = 0; i < sftpBatchWidth; i++)
            'Failed. It may be deleted already',
          for (var i = sftpBatchWidth; i < paths.length; i++) 'Not attempted',
        ]);
      });
      SftpFolderServer.nonsense.forEach(check);
    });

    test('an earlier refusal does not hide a lost connection', () async {
      final host = InMemorySftpClient();
      for (final path in paths) {
        host.writeFile(path, [1]);
      }
      final sftp = DistantSftpClient(host)..failures[paths.first] = _refusal;
      sftp.onRequest = (requests) {
        if (requests == sftpBatchWidth + 1) sftp.drop();
      };
      final report = await deleteSftpFiles(
        sftp: sftp,
        files: [for (final path in paths) _file(path)],
        progress: SftpBatchProgress(verb: 'Deleting', total: paths.length),
      );
      expect(report.firstError, same(_refusal));
      expect(report.unanswered, isTrue);
    });
  });

  group('moveSftpFiles', () {
    Future<SftpBatchReport> move(
      DistantSftpClient sftp,
      List<String> paths, {
      SftpBatchProgress? progress,
    }) => moveSftpFiles(
      sftp: sftp,
      files: [for (final path in paths) _file(path)],
      destination: '/to',
      progress:
          progress ?? SftpBatchProgress(verb: 'Moving', total: paths.length),
    );

    InMemorySftpClient hostWith(Iterable<String> paths) {
      final host = InMemorySftpClient()
        ..directories.addAll(['/a', '/b', '/to']);
      for (final path in paths) {
        host.writeFile(path, utf8.encode(path));
      }
      return host;
    }

    String at(InMemorySftpClient host, String path) =>
        utf8.decode(host.files[path] ?? const []);

    test(
      'cancel while checking a destination stops the pending move',
      () async {
        final host = hostWith(['/a/file']);
        final progress = SftpBatchProgress(verb: 'Moving', total: 1);
        final sftp = DistantSftpClient(host)
          ..onRequest = (_) => progress.cancel();
        final report = await move(sftp, ['/a/file'], progress: progress);
        expect(report.cancelled, isTrue);
        expect(at(host, '/a/file'), '/a/file');
        expect(host.files, isNot(contains('/to/file')));
      },
    );

    test('waits for two round trips per sixteen files', () {
      final paths = [for (var i = 0; i < 100; i++) '/a/$i.txt'];
      final host = hostWith(paths);
      final sftp = DistantSftpClient(
        host,
        roundTrip: const Duration(milliseconds: 100),
      );
      expect(
        _timeFor(() async {
          expect((await move(sftp, paths)).allDone, isTrue);
        }),
        const Duration(milliseconds: 100 * 2 * 7),
      );
      expect(sftp.requests, 200);
      expect(host.files.keys, everyElement(startsWith('/to/')));
    });

    for (final replaces in [false, true]) {
      for (final (first, second) in [
        ('x.txt', 'x.txt'),
        ('A.txt', 'a.txt'),
        ('r\u00e9sum\u00e9.pdf', 're\u0301sume\u0301.pdf'),
        ('\u212aelvin', 'kelvin'),
        ('ab', 'a\u200db'),
      ]) {
        test('keeps both of two files the host gives one name '
            '($first and $second, plain renames '
            '${replaces ? 'replace' : 'refuse'})', () async {
          final host = hostWith(['/a/$first', '/a/other', '/b/$second']);
          final sftp = DistantSftpClient(host)
            ..fold = _foldLikeMacOs
            ..plainRenameReplaces = replaces;
          final report = await move(sftp, [
            '/a/$first',
            '/a/other',
            '/b/$second',
          ]);

          expect(_results(report), [
            '$first: done',
            'other: done',
            '$second: failed A file with this name is already here',
          ]);
          expect(at(host, '/to/$first'), '/a/$first');
          expect(at(host, '/b/$second'), '/b/$second');
          expect(host.files, hasLength(3));
        });
      }
    }

    test('a name that only the server takes for the same is refused', () async {
      // The app cannot know what a host makes of names; the server does.
      final host = hostWith(['/a/colour', '/b/color']);
      final sftp = DistantSftpClient(host)
        ..fold = (path) => path.replaceAll('ou', 'o');
      expect(_results(await move(sftp, ['/a/colour', '/b/color'])), [
        'colour: done',
        'color: failed A file with this name is already here',
      ]);
      expect(at(host, '/to/colour'), '/a/colour');
      expect(at(host, '/b/color'), '/b/color');
    });

    test(
      'keeps every source when non-replacing rename is unsupported',
      () async {
        final paths = [for (var i = 0; i < 40; i++) '/a/$i.txt'];
        for (final code in [
          SftpStatusCode.permissionDenied,
          SftpStatusCode.opUnsupported,
        ]) {
          final host = hostWith([...paths, '/to/7.txt']);
          final sftp = DistantSftpClient(host)
            ..plainRenameFailure = SftpStatusError(code, 'refused');
          final report = await move(sftp, paths);
          expect(report.doneCount, 0);
          expect(
            report.results[7].detail,
            'A file with this name is already here',
          );
          expect(at(host, '/to/7.txt'), '/to/7.txt');
          for (final path in paths) {
            expect(at(host, path), path);
          }
          expect(host.files, hasLength(paths.length + 1));
        }
      },
    );
  });

  test('random moves end like one file at a time and lose nothing', () async {
    const names = [
      'x.txt',
      'X.txt',
      'caf\u00e9 1',
      'cafe\u0301 1',
      'caf\u00e9 2',
      'k',
      '\u212a',
      '\u5199\u771f.jpg',
      '\u753b\u50cf.jpg',
      'LONGNA~1.TXT',
      'y',
    ];
    for (var seed = 0; seed < 200; seed++) {
      final random = Random(seed);
      final fold = random.nextBool() ? _foldLikeMacOs : null;
      final replaces = random.nextBool();
      final posixRename = random.nextInt(4) > 0;
      // No folder holds two names that the host takes for one.
      final all = <String, String>{};
      for (final folder in ['/a', '/b', '/c', '/to']) {
        for (final name in [...names]..shuffle(random)) {
          final path = '$folder/$name';
          if (random.nextInt(folder == '/to' ? 6 : 2) == 0) {
            all.putIfAbsent(fold?.call(path) ?? path, () => path);
          }
        }
      }
      final selected = [...all.values]..shuffle(random);
      if (selected.isEmpty) continue;
      selected.length = 1 + random.nextInt(selected.length);
      final failures = {
        for (final path in selected)
          if (random.nextInt(12) == 0)
            // A host that denies having a file in the destination would lose
            // it one at a time too.
            path: SftpStatusError(
              path.startsWith('/to/')
                  ? 3 + random.nextInt(6)
                  : 2 + random.nextInt(7),
              'refused',
            ),
      };
      final cancelAt = random.nextInt(4) == 0 ? random.nextInt(40) : -1;
      final dropAt = random.nextInt(4) == 0 ? random.nextInt(40) : -1;

      Future<(List<String>, Map<String, String>)> run({
        required bool parallel,
      }) async {
        final host = InMemorySftpClient()
          ..directories.addAll(['/a', '/b', '/c', '/to'])
          ..posixRename = posixRename;
        for (final path in all.values) {
          host.writeFile(path, utf8.encode(path));
        }
        final sftp = DistantSftpClient(host, shuffle: Random(seed))
          ..fold = fold
          ..plainRenameReplaces = replaces
          ..failures.addAll(failures);
        final progress = SftpBatchProgress(verb: '', total: selected.length);
        _expectSteadyProgress(progress);
        if (parallel) {
          sftp.onRequest = (requests) {
            if (requests == cancelAt) progress.cancel();
            if (requests == dropAt) sftp.drop();
          };
        }
        final report = parallel
            ? await moveSftpFiles(
                sftp: sftp,
                files: [for (final path in selected) _file(path)],
                destination: '/to',
                progress: progress,
              )
            // One at a time, the way it was before.
            : await runSftpBatch<String>(
                items: selected,
                nameOf: p.posix.basename,
                progress: progress,
                run: (path, _) async {
                  if (p.posix.dirname(path) == '/to') {
                    throw const SftpBatchItemSkipped('Already in this folder');
                  }
                  final target = '/to/${p.posix.basename(path)}';
                  if (await RemoteFileService.exists(sftp, target)) {
                    throw const SftpBatchItemFailure(
                      'A file with this name is already here',
                    );
                  }
                  await sftp.rename(path, target);
                },
              );
        // Requests that were under way when the connection dropped.
        await pumpEventQueue();
        return (
          _results(report),
          host.files.map(
            (path, content) => MapEntry(path, utf8.decode(content)),
          ),
        );
      }

      final (results, files) = await run(parallel: true)
          .timeout(const Duration(seconds: 20));
      // Whatever happens, every file is still there, once.
      expect(
        files.values,
        unorderedEquals(all.values),
        reason: 'seed $seed: $results',
      );
      for (final (index, path) in selected.indexed) {
        if (results[index].endsWith(': done')) {
          expect(files, isNot(contains(path)), reason: 'seed $seed: $path');
        } else if (dropAt < 0) {
          expect(files[path], path, reason: 'seed $seed: $path');
        }
      }
      if (cancelAt < 0 && dropAt < 0) {
        final (reference, remaining) = await run(parallel: false);
        expect(results, reference, reason: 'seed $seed: $selected');
        expect(files, remaining, reason: 'seed $seed: $selected');
      }
    }
  });

  test('hard links need a success status and release unanswered requests', () {
    for (final code in [SftpStatusCode.ok, SftpStatusCode.eof, null]) {
      fakeAsync((clock) {
        final server = SftpFolderServer(
          [],
          hardLinkStatus: code,
          dropHardLink: code == null,
        );
        Object? result;
        unawaited(
          SftpClient.withRequestTimeout(
            const Duration(seconds: 10),
            () => server.sftp.hardLink('/tmp/stage', '/tmp/final'),
          ).then<void>(
            (_) {
              result = 'ok';
            },
            onError: (Object e) {
              result = e;
            },
          ),
        );
        clock.elapse(const Duration(seconds: 30));
        expect(result, switch (code) {
          SftpStatusCode.ok => 'ok',
          null => isA<TimeoutException>(),
          _ => isA<SftpError>(),
        });
        server.expectNothingLeft(clock);
      });
    }
  });

  test('a silent write cannot hold a cancelled batch or leak its request', () {
    fakeAsync((clock) {
      final server = SftpFolderServer([], dropWrites: true);
      final file = SftpFile(server.sftp, Uint8List.fromList([1]));
      final progress = SftpBatchProgress(verb: 'Uploading', total: 2);
      SftpBatchReport? report;
      unawaited(
        runSftpBatch<String>(
          items: ['a', 'b'],
          progress: progress,
          nameOf: (s) => s,
          run: (name, _) => file.writeBytes(Uint8List(8)),
        ).then((value) => report = value),
      );
      clock.elapse(const Duration(seconds: 1));
      expect(server.requestIds, hasLength(1));
      progress.cancel();
      clock.elapse(const Duration(minutes: 3));
      expect(report?.cancelled, isTrue);
      expect(server.requestIds, hasLength(1));
      server.expectNothingLeft(clock);
    });
  });

  test('batch deadlines do not interrupt a slow editor save', () {
    final host = InMemorySftpClient()..writeFile('/home/demo/note', [1]);
    final sftp = DistantSftpClient(
      host,
      roundTrip: const Duration(seconds: 15),
    );
    final elapsed = _timeFor(() async {
      await const RemoteFileService().replaceFileBytes(
        sftp: sftp,
        remotePath: '/home/demo/note',
        bytes: Uint8List.fromList([2, 3]),
      );
    });
    expect(elapsed, greaterThan(const Duration(seconds: 12)));
    expect(host.files['/home/demo/note'], [2, 3]);
  });

  group('uploadSftpFiles', () {
    AppPlatformFile local(String name, String content) =>
        AppPlatformFile(name: name, bytes: utf8.encode(content));

    Future<SftpBatchReport> upload(
      SftpClient sftp,
      List<AppPlatformFile> files, {
      SftpBatchProgress? progress,
      int width = sftpBatchWidth,
    }) => uploadSftpFiles(
      sftp: sftp,
      service: const RemoteFileService(),
      files: files,
      destination: '/to',
      progress:
          progress ?? SftpBatchProgress(verb: 'Uploading', total: files.length),
      width: width,
    );

    InMemorySftpClient emptyHost() =>
        InMemorySftpClient()..directories.add('/to');

    Map<String, String> contentOf(InMemorySftpClient host) =>
        host.files.map((path, content) => MapEntry(path, utf8.decode(content)));

    test(
      'a file staged for publication is private on the first write',
      () async {
        final host = emptyHost();
        final report = await upload(DistantSftpClient(host), [
          local('a', 'ours'),
          local('b', 'other'),
        ]);
        expect(report.allDone, isTrue);
        expect(host.modeAtFirstWrite.values, everyElement(0x180));
      },
    );

    test('publishing does not overwrite a concurrent create on a server whose rename replaces', () async {
      final host = emptyHost();
      final sftp = DistantSftpClient(host)..plainRenameReplaces = true;
      host.afterClose = (_) {
        host.files.putIfAbsent(
          '/to/a',
          () => Uint8List.fromList('theirs'.codeUnits),
        );
      };
      final report = await upload(sftp, [
        local('a', 'ours'),
        local('b', 'other'),
      ]);
      expect(contentOf(host)['/to/a'], 'theirs');
      expect(report.results.first.outcome, SftpBatchOutcome.failed);
    });

    test('a disappeared replacement is never recreated', () async {
      final host = emptyHost()..writeFile('/to/a', 'old'.codeUnits);
      final sftp = DistantSftpClient(host);
      host.afterWrite = (_) {
        host.deleteFile('/to/a');
      };
      final report = await upload(sftp, [
        local('a', 'ours'),
        local('b', 'other'),
      ]);
      expect(report.results.first.outcome, SftpBatchOutcome.failed);
      expect(host.files, isNot(contains('/to/a')));
    });

    test('a group change blocks a replacement', () async {
      final host = emptyHost()..writeFile('/to/a', 'old'.codeUnits);
      host.afterWrite = (_) {
        host.groups['/to/a'] = 2000;
      };
      final report = await upload(DistantSftpClient(host), [
        local('a', 'ours'),
        local('b', 'other'),
      ]);
      expect(report.results.first.outcome, SftpBatchOutcome.failed);
      expect(contentOf(host)['/to/a'], 'old');
      expect(host.groups['/to/a'], 2000);
    });

    test(
      'private creation, publication and cleanup take seven trips per group',
      () {
        Duration timeFor({required int width}) {
          final host = emptyHost();
          final sftp = DistantSftpClient(
            host,
            roundTrip: const Duration(milliseconds: 100),
          );
          final took = _timeFor(() async {
            final report = await upload(sftp, [
              for (var i = 0; i < 100; i++) local('$i.txt', '$i'),
            ], width: width);
            expect(report.allDone, isTrue);
          });
          expect(contentOf(host), {
            for (var i = 0; i < 100; i++) '/to/$i.txt': '$i',
          });
          expect(host.modes.values.toSet(), {0x180});
          return took;
        }

        expect(timeFor(width: 1), const Duration(milliseconds: 100 * 5 * 100));
        expect(
          timeFor(width: 16),
          const Duration(milliseconds: 100 * (2 + 7 * 7)),
        );
      },
    );

    test('Cancel while opening a file prevents the first write', () async {
      final host = emptyHost();
      final progress = SftpBatchProgress(verb: 'Uploading', total: 2);
      final sftp = DistantSftpClient(host);
      sftp.onRequest = (_) {
        if (sftp.openFiles > 0) progress.cancel();
      };
      final report = await upload(sftp, [
        local('a', 'a'),
        local('b', 'b'),
      ], progress: progress);
      expect(report.cancelled, isTrue);
      expect(report.doneCount, 0);
      expect(host.files, isEmpty);
      expect(host.modeAtFirstWrite, isEmpty);
    });

    test('an unverified staging name is never written or removed', () async {
      final host = emptyHost();
      final sftp = DistantSftpClient(host)..parentOwner = 2000;
      var removed = 0;
      sftp.onRemove = () async {
        removed++;
      };
      final report = await upload(sftp, [local('a', 'one'), local('b', 'two')]);
      expect(removed, 0);
      expect(sftp.linksAttempted, 0);
      expect(report.allDone, isTrue);
      expect(report.warning, contains('hidden'));
      expect(contentOf(host)['/to/a'], 'one');
      expect(contentOf(host)['/to/b'], 'two');
      expect(host.modeAtFirstWrite.keys, unorderedEquals(['/to/a', '/to/b']));
      final probes = host.files.entries.where(
        (entry) => entry.key.startsWith('/to/.monkeyssh-upload-'),
      );
      expect(probes, isNotEmpty);
      expect(probes.every((entry) => entry.value.isEmpty), isTrue);
    });

    test('a late create also blocks the serial fallback', () async {
      final host = emptyHost();
      final sftp = DistantSftpClient(host)
        ..hardLinks = false
        ..onRequest = (n) {
          if (n == 2) host.writeFile('/to/a', 'theirs'.codeUnits);
        };
      final report = await upload(sftp, [local('a', 'a'), local('b', 'b')]);
      expect(report.results.first.detail, contains('already here'));
      expect(report.firstError, isA<RemoteFileRefusedException>());
      expect(report.doneCount, 0);
      expect(contentOf(host), {'/to/a': 'theirs'});
    });

    test(
      'a refused replacement never recreates or overwrites an intervening edit',
      () async {
        for (final removed in [true, false]) {
          final host = emptyHost()
            ..posixRename = false
            ..writeFile('/to/a', 'old'.codeUnits);
          var attempts = 0;
          host.onRefusedRename = (_, path) {
            attempts++;
            if (removed) {
              host.deleteFile(path);
            } else {
              host.writeFile(path, 'new'.codeUnits);
            }
          };
          final report = await upload(DistantSftpClient(host), [
            local('a', 'ours'),
            local('b', 'b'),
          ]);
          expect(report.results.first.outcome, SftpBatchOutcome.failed);
          expect(attempts, 1);
          expect(contentOf(host)['/to/a'], removed ? isNull : 'new');
        }
      },
    );

    test(
      'no path-based publication if the parent allows other writers',
      () async {
        final host = emptyHost();
        final sftp = DistantSftpClient(host)..shared = true;
        final report = await upload(sftp, [
          local('a', 'one'),
          local('b', 'two'),
        ]);
        expect(report.allDone, isTrue);
        expect(sftp.linksAttempted, 0);
        expect(sftp.mostOpenFiles, 1);
        expect(contentOf(host), {'/to/a': 'one', '/to/b': 'two'});
      },
    );

    group('into a folder that its group can write to', () {
      const u = 'u:x:1000:1000::/home/u:/bin/sh';
      // With its comment, this makes a list of 256 KB, one byte too long.
      final full = 'u:x:1000:\n#${'\ng:x:1:' * 37446}';
      SftpFileAttrs folder(int mode, {int user = 1000, int group = 1000}) =>
          SftpFileAttrs(
            mode: SftpFileMode.value(0x4000 | mode),
            userID: user,
            groupID: group,
          );

      /// A host with the account `u`, whose folder `/to` has mode 0775.
      DistantSftpClient server({
        String? passwd = u,
        String? group = 'u:x:1000:',
        String? nsswitch = 'passwd: files systemd\ngroup:  files systemd',
        String? mounts = '29 1 8:1 / / rw,noatime shared:1 - ext4 /dev/sda1 rw',
        SftpFileAttrs? to,
      }) {
        final host = emptyHost()..directories.add('/to/sub');
        void list(String path, String? lines) {
          if (lines == null) return;
          host.writeFile(path, '# comment\n$lines\n'.codeUnits);
        }

        list('/etc/passwd', passwd);
        list('/etc/group', group);
        list('/etc/nsswitch.conf', nsswitch);
        list('/proc/self/mountinfo', mounts);
        return DistantSftpClient(host)
          ..folders['/'] = folder(0x1ED, user: 0, group: 0)
          ..folders['/to'] = to ?? folder(0x1FD)
          ..folders['/to/sub'] = folder(0x1FD);
      }

      Future<int?> owner(DistantSftpClient sftp, [String to = '/to']) =>
          RemoteFileService.batchStagingOwner(sftp, to, checkCancelled: () {});

      Future<DistantSftpClient> uploaded(DistantSftpClient sftp) async {
        final names = [for (var i = 0; i < 40; i++) '$i.txt'];
        final report = await upload(sftp, [
          for (final name in names) local(name, name),
        ]);
        expect(report.allDone, isTrue);
        expect(report.warning, isNull);
        expect(
          contentOf(sftp.host)
            ..removeWhere((path, _) => path.startsWith(RegExp('/(etc|proc)/'))),
          {for (final name in names) '/to/$name': name},
        );
        return sftp;
      }

      test('many files at once if nobody else is in it', () async {
        final sftp = await uploaded(server());
        expect(sftp.mostOpenFiles, sftpBatchWidth);
        expect(sftp.linksAttempted, 40);
      });

      test('one at a time if somebody else is in it', () async {
        final sftp = await uploaded(server(group: 'u:x:1000:www-data'));
        expect(sftp.linksAttempted, 0);
        // The lists are read together, before the first file.
        expect(sftp.mostOpenFiles, 4);
      });

      test('one at a time if the lists cannot be read in time', () {
        fakeAsync((clock) {
          final sftp = server()..hangingFiles.add('/etc/group');
          var ended = false;
          unawaited(uploaded(sftp).then((_) => ended = true));
          clock.elapse(const Duration(minutes: 5));
          expect(ended, isTrue);
          expect(sftp.linksAttempted, 0);
        });
      });

      test('the numbers of the account and its group may differ', () async {
        final sftp = server(
          passwd: 'root:x:0:0::/root:/bin/sh\nu:x:1000:1234::/home/u:/bin/sh',
          group: 'docker:x:1000:other\nu:x:1234:u',
          nsswitch: 'passwd:\tfiles\tsystemd\ngroup:\tfiles',
          to: folder(0x1FD, group: 1234),
        )..folders['/to/sub'] = folder(0x1ED, group: 1234);
        // Every host that systemd runs has this one.
        const services = '/run/systemd/userdb';
        sftp.host
          ..directories.add(services)
          ..writeFile('$services/io.systemd.DynamicUser', const []);
        expect(await owner(sftp, '/to/sub'), 1000);
      });

      test('the lists have the usual system accounts', () async {
        final sftp = server(
          passwd:
              'root:x:0:0:root:/root:/bin/bash\n'
              'nobody:x:65534:65534:nobody:/nonexistent:/usr/sbin/nologin\n'
              '_apt:x:42:65534::/nonexistent:/usr/sbin/nologin\n'
              'systemd-network:!*:998:998:Network Management:/:/sbin/nologin\n'
              'Debian-exim:x:101:103::/var/spool/exim4:/usr/sbin/nologin\n'
              'pc\$:x:1001:1001:A computer:/dev/null:/bin/false\n'
              'first.last@example.com:x:1002:1002::/:\n'
              'u:x:1000:1000:J\xc3\xbcrgen,Room 1,,:/home/u:/bin/zsh\n',
          group:
              'root:x:0:\n'
              'sudo:x:27:u,first.last@example.com\n'
              'systemd-journal:!*:999:\n'
              'sync:*:4:\n\n'
              'nogroup:x:65534:\n'
              'u:x:1000:u',
          nsswitch:
              '#\tThe order matters.\n\n'
              'passwd:         files systemd\n'
              'group:          files systemd \n'
              'hosts:  mymachines resolve [!UNAVAIL=return] files dns\n'
              'netgroup:       nis',
          mounts:
              '22 29 0:20 / /proc rw,nosuid - proc proc rw\n'
              '29 1 0:25 /@ / rw,relatime shared:1 - btrfs /dev/sda2 rw\n'
              '70 29 7:1 / /media/a\\040b\xc3\xa0 ro - squashfs /dev/loop1 ro',
        );
        expect(await owner(sftp), 1000);
      });

      test('a list of just under 256 KB is read', () async {
        final sftp = server(group: full.replaceFirst('#', ''));
        expect(await owner(sftp), 1000);
      });

      final others = {
        'another account has it as its main group': server(
          passwd: '$u\nv:x:1001:1000::/home/v:/bin/sh',
        ),
        'it is a shared group': server(
          group: 'u:x:1000:\ndevs:x:2000:u,v',
          to: folder(0x5FD, group: 2000),
        ),
        'the owner is not in it': server(
          group: 'u:x:1000:\ndevs:x:2000:',
          to: folder(0x1FD, group: 2000),
        ),
        'it is not in the list': server(group: 'root:x:0:'),
        'accounts also come from a directory service': server(
          nsswitch: 'passwd: files sss\ngroup: files',
        ),
        'groups also come from a directory service': server(
          nsswitch: 'passwd: files\ngroup: files [SUCCESS=merge] ldap',
        ),
        'memberships also come from a directory service': server(
          nsswitch: 'passwd: files\ngroup: files\ninitgroups: files sss',
        ),
        'systemd may know other members': server()
          ..host.directories.add('/etc/userdb'),
        'another service may know other members': server()
          ..host.directories.add('/run/systemd/userdb')
          ..host.writeFile('/run/systemd/userdb/io.systemd.Home', const []),
        'two names differ only in a space at the end': server(
          passwd: '$u\nu\xa0:x:1001:1001::/:/bin/sh',
          group: 'u:x:1000:u,u\xa0',
        ),
        'another account has the same name': server(
          passwd: '$u\nv:x:1001:1000::/:/bin/sh\nv:x:1000:2000::/:/bin/sh',
        ),
        'two names differ only in bytes that are no text': server(
          passwd: 'u\xff:x:1000:1000::/:/bin/sh\nu\xfe:x:1001:1000::/:/bin/sh',
        ),
        'the lists may include others': server(
          nsswitch: 'passwd: compat\ngroup: compat',
        ),
        'it is the group of nobody': server(
          passwd: 'u:x:1000:65534::/:/bin/sh',
          group: 'u:x:65534:',
          to: folder(0x1FD, group: 65534),
        ),
        'systemd may know other members from the administrator': server()
          ..host.directories.add('/usr/local/lib/userdb'),
        'a list includes another': server(passwd: '$u\n+::::::'),
        'there is no list of accounts': server(passwd: null),
        'there is no list of groups': server(group: null),
        'the sources cannot be read': server(nsswitch: null),
        'the server shows a folder of its own as the root': server(
          mounts: '30 29 0:20 / /proc rw - proc proc rw',
        ),
        'the mounts cannot be read': server(mounts: null),
        'the sources are not named': server(nsswitch: 'hosts: files dns'),
        'a list makes no sense': server(group: 'u:x:1000:\nu'),
        'a list is too long to read': server(group: '$full\nw:x:1000:v'),
        'a list is just as long as may be read': server(group: full),
        'a list ends within a line': server()
          ..host.writeFile('/etc/group', 'u:x:1000:'.codeUnits),
        // Systems end the name of a member there, and see `v`.
        'a zero byte hides another member': server(
          passwd:
              '$u\nv:x:1001:2000::/:/bin/sh\n'
              'v\x00w:x:1000:2000::/:/bin/sh',
          group: 'u:x:1000:u,v\x00w',
        ),
        // Systems end a line there, and see the number 1000.
        'the accounts have a zero byte': server(
          passwd: '$u\nv:x:1001:1000\x00:/:/bin/sh',
        ),
        'the groups have a zero byte': server(group: 'u:x:1000:\nv:x:1\x00:'),
        'the sources have a zero byte': server(
          nsswitch: 'passwd: files\ngroup: files\ninitgroups\x00: files',
        ),
        'a comment about an account has a zero byte': server(
          passwd: 'u:x:1000:1000:U\x00:/home/u:/bin/sh',
        ),
        // Only a line feed ends a line.
        'a carriage return hides another member': server(
          group: 'u:x:1000:\r#,v',
        ),
        'a number has a control character': server(
          passwd: '$u\nv:x:1001:1000\x01::/:/bin/sh',
        ),
        // Some systems keep only the lower 32 bits, which are 1000.
        'a number is too large': server(
          passwd: '$u\nv:x:1001:${0x100000000 + 1000}::/:/bin/sh',
        ),
        for (final number in ['0x3e8', '+1000', ' 1000', '1000 ', '01000'])
          'a number is written as "$number"': server(
            passwd: '$u\nv:x:$number:2000::/:/bin/sh',
            group: 'u:x:1000:v',
          ),
        'the number of a group starts with a zero': server(
          passwd: '$u\nv:x:1001:01000::/:/bin/sh',
        ),
        // Systems also take a space for the colon.
        'the sources have no colon': server(
          nsswitch: 'passwd: files\ngroup: files\ninitgroups sss',
        ),
        'others can join it with a password': server(
          group: r'u:$6$salt$hash:1000:',
        ),
        'everybody can write to it': server(to: folder(0x1FF)),
        'everybody can write to it, but remove only their own': server(
          to: folder(0x3FF),
        ),
        'it belongs to root': server(
          passwd: 'root:x:0:0::/root:/bin/sh',
          group: 'root:x:0:',
          to: folder(0x1FD, user: 0, group: 0),
        ),
        'a folder above has another group': server(
          to: folder(0x1FD, group: 2000),
        ),
        'a folder above has the own group, but not this one': server()
          ..folders['/to/sub'] = folder(0x1FD, group: 2000),
      };
      for (final MapEntry(key: reason, value: sftp) in others.entries) {
        test('not at once if $reason', () async {
          await expectLater(
            owner(
              sftp,
              reason.startsWith('a folder above') ? '/to/sub' : '/to',
            ),
            throwsA(isA<RemoteFileRefusedException>()),
          );
        });
      }

      test('a share still needs a folder that nobody else can write '
          'to', () async {
        final sftp = server();
        await expectLater(
          const RemoteFileService().createFileBytes(
            sftp: sftp,
            remotePath: '/to/shared.txt',
            bytes: Uint8List(1),
            requireStaging: true,
          ),
          throwsA(
            isA<RemoteFileRefusedException>().having(
              (error) => error.message,
              'message',
              'Cannot verify a private upload path.',
            ),
          ),
        );
      });
    });

    test(
      'cancelling a direct upload never deletes a concurrent replacement',
      () async {
        final host = emptyHost();
        final sftp = DistantSftpClient(host)..shared = true;
        final progress = SftpBatchProgress(verb: 'Uploading', total: 2);
        var swapped = false;
        sftp.onRequest = (_) {
          if (sftp.openFiles > 0 && !swapped) {
            swapped = true;
            host
              ..deleteFile('/to/a')
              ..writeFile('/to/a', 'theirs'.codeUnits);
            progress.cancel();
          }
        };
        final report = await upload(sftp, [
          local('a', 'ours'),
          local('b', 'b'),
        ], progress: progress);
        expect(swapped, isTrue);
        expect(contentOf(host), {'/to/a': 'theirs'});
        expect(report.results.first.detail, contains('Check the destination'));
        expect(report.doneCount, 0);
      },
    );

    test('an unknown negative picker size takes the entire budget', () async {
      final host = emptyHost();
      final sftp = DistantSftpClient(host);
      final report = await upload(sftp, [
        AppPlatformFile(name: 'a', size: -1, bytes: Uint8List(9)),
        AppPlatformFile(name: 'b', size: -1, bytes: Uint8List(11)),
      ]);
      expect(report.allDone, isTrue);
      expect(sftp.mostOpenFiles, 1);
    });

    test(
      'a definite link refusal drains staged writes before exclusive creation',
      () async {
        final host = emptyHost();
        final sftp = DistantSftpClient(host)
          ..hardLinkError = SftpStatusError(
            SftpStatusCode.opUnsupported,
            'filesystem',
          );
        final report = await upload(sftp, [
          for (var i = 0; i < 30; i++) local('file$i', 'value$i'),
        ]);
        expect(report.allDone, isTrue);
        expect(sftp.linksAttempted, inInclusiveRange(1, 16));
        expect(contentOf(host), {
          for (var i = 0; i < 30; i++) '/to/file$i': 'value$i',
        });
      },
    );

    test('a lost link reply is never retried', () async {
      final host = emptyHost();
      final sftp = DistantSftpClient(host)
        ..hardLinkError = SftpAbortError('lost');
      final report = await upload(sftp, [local('a', 'one'), local('b', 'two')]);
      expect(report.warning, contains('Reconnect'));
      expect(report.results.first.detail, contains('Check the destination'));
      expect(report.doneCount, 0);
      expect(host.files, isEmpty);
    });

    test('stalled close and remove cannot hide a permission failure', () {
      final host = emptyHost();
      final sftp = DistantSftpClient(host)
        ..ignoresPrivateMode = true
        ..hangClose = true
        ..onRemove = () => Completer<void>().future;
      final took = _timeFor(() async {
        final report = await upload(sftp, [
          local('a', 'one'),
          local('b', 'two'),
        ]);
        expect(report.results.first.detail, contains('private'));
        expect(host.modeAtFirstWrite, isEmpty);
      });
      expect(took, lessThanOrEqualTo(const Duration(seconds: 3)));
    });

    test('a replacement remains successful if removing the folder stalls', () {
      final host = emptyHost()..writeFile('/to/a', [1]);
      final sftp = DistantSftpClient(host)..hangRmdir = true;
      final took = _timeFor(() async {
        final report = await upload(sftp, [local('a', 'one')]);
        expect(report.allDone, isTrue);
        expect(report.unanswered, isTrue);
        expect(report.unconfirmed, isFalse);
        expect(contentOf(host)['/to/a'], 'one');
      });
      expect(took, lessThanOrEqualTo(const Duration(seconds: 2)));
    });

    for (final change in ['removed', 'retargeted', 'unchanged']) {
      test(
        'a $change symlink is checked before publishing a replacement',
        () async {
          final host = emptyHost()
            ..writeFile('/to/old', 'first'.codeUnits)
            ..writeFile('/to/new', 'second'.codeUnits);
          host.links['/to/link'] = '/to/old';
          var wrote = false;
          host.afterWrite = (_) {
            wrote = true;
            if (change == 'removed') host.links.remove('/to/link');
            if (change == 'retargeted') host.links['/to/link'] = '/to/new';
          };
          final report = await upload(DistantSftpClient(host), [
            local('link', 'mine'),
          ]);
          expect(wrote, isTrue);
          expect(report.allDone, change == 'unchanged');
          expect(contentOf(host), {
            '/to/new': 'second',
            '/to/old': change == 'unchanged' ? 'mine' : 'first',
          });
          expect(host.links['/to/link'], switch (change) {
            'removed' => null,
            'retargeted' => '/to/new',
            _ => '/to/old',
          });
        },
      );
    }

    test(
      'a generic link failure never retries even when the name is free',
      () async {
        final host = emptyHost();
        final sftp = DistantSftpClient(host)..hardLinkError = _refusal;
        final report = await upload(sftp, [
          local('a', 'one'),
          local('b', 'two'),
        ]);
        expect(report.doneCount, 0);
        expect(host.files, isEmpty);
        expect(sftp.linksAttempted, 2);
      },
    );
    test(
      'a lost exclusive open warns about an unconfirmed destination',
      () async {
        final host = emptyHost();
        final sftp = DistantSftpClient(host)..loseOpenReply = true;
        final report = await upload(sftp, [local('a', 'one')]);
        expect(report.results.single.detail, contains('Check the destination'));
        expect(host.files['/to/a'], isEmpty);
      },
    );
    test(
      'a negative or missing target size fails before uploading through a link',
      () async {
        final host = emptyHost()
          ..omitMetadata = true
          ..writeFile('/to/target', [1]);
        host.links['/to/a'] = '/to/target';
        final report = await upload(DistantSftpClient(host), [
          local('a', 'one'),
        ]);
        expect(report.doneCount, 0);
        expect(host.modeAtFirstWrite, isEmpty);
      },
    );
    for (final which in ['parent', 'close', 'link']) {
      test(
        'a stalled $which reply ends the batch without reporting success',
        () {
          final host = emptyHost();
          final sftp = DistantSftpClient(host)
            ..hangStat = which == 'parent'
            ..hangClose = which == 'close'
            ..hangLink = which == 'link';
          final took = _timeFor(() async {
            final report = await upload(sftp, [
              local('a', 'one'),
              local('b', 'two'),
            ]);
            expect(report.doneCount, 0);
            expect(sftp.linksAttempted, which == 'link' ? 2 : 0);
            expect(host.files, isEmpty);
          });
          expect(took, lessThanOrEqualTo(const Duration(seconds: 35)));
        },
      );
    }
    test('cancelling the first parent lookup prevents the rest', () async {
      final host = emptyHost();
      final progress = SftpBatchProgress(verb: 'Uploading', total: 2);
      final sftp = DistantSftpClient(host)
        ..onRequest = (_) => progress.cancel();
      final report = await upload(sftp, [
        local('a', 'one'),
        local('b', 'two'),
      ], progress: progress);
      expect(report.cancelled, isTrue);
      expect(sftp.requests, 1);
    });
    test('Cancel before a zero-byte close stops publication', () async {
      final host = emptyHost();
      final progress = SftpBatchProgress(verb: 'Uploading', total: 2);
      final sftp = DistantSftpClient(host)..onClose = progress.cancel;
      final report = await upload(sftp, [
        local('a', ''),
        local('b', ''),
      ], progress: progress);
      expect(report.doneCount, 0);
      expect(host.files, isEmpty);
    });
    test('a growing source cannot overrun its reservation', () async {
      final host = emptyHost();
      final report = await upload(DistantSftpClient(host), [
        AppPlatformFile(name: 'a', bytes: Uint8List(11), size: 2),
        local('b', 'two'),
      ]);
      expect(report.results.first.outcome, SftpBatchOutcome.failed);
      expect(host.files, isNot(contains('/to/a')));
      expect(host.modeAtFirstWrite, hasLength(1));
    });

    test('an earlier failure cannot hide a lost publication reply', () async {
      final host = emptyHost();
      final sftp = DistantSftpClient(host)
        ..hardLinkError = SftpAbortError('lost');
      sftp.failures['/to/a'] = SftpStatusError(
        SftpStatusCode.permissionDenied,
        'refused',
      );
      final report = await upload(sftp, [local('a', 'one'), local('b', 'two')]);
      expect(report.firstError, isA<SftpStatusError>());
      expect(report.results.last.detail, contains('Check the destination'));
      expect(report.warning, contains('Reconnect'));
    });

    test('the last of several files with one name stays', () async {
      final host = emptyHost()..writeFile('/to/old.txt', 'old'.codeUnits);
      final sftp = DistantSftpClient(host)..fold = _foldLikeMacOs;
      final report = await upload(sftp, [
        local('x.txt', 'first'),
        local('old.txt', 'new'),
        local('X.txt', 'second'),
        local('caf\u00e9', 'third'),
        local('x.txt', 'fourth'),
        local('cafe\u0301', 'fifth'),
      ]);
      expect(report.allDone, isTrue);
      expect(contentOf(host), {
        '/to/x.txt': 'fourth',
        '/to/old.txt': 'new',
        '/to/caf\u00e9': 'fifth',
      });
      expect(host.directories, {'/', '/home/demo', '/to'});
    });

    test('Cancel removes new files and completes replaced ones', () async {
      final host = emptyHost()..writeFile('/to/old.txt', 'old'.codeUnits);
      final sftp = DistantSftpClient(host);
      final progress = SftpBatchProgress(verb: 'Uploading', total: 20);
      host.afterWrite = (_) => progress.cancel();
      const size = 3 * _mib ~/ 2;
      final large = Uint8List(size)..fillRange(0, size, 65);
      final report = await upload(sftp, [
        // Several writes each, so that Cancel falls between them.
        AppPlatformFile(name: 'new.bin', bytes: large),
        AppPlatformFile(
          name: 'old.txt',
          bytes: Uint8List.sublistView(large, 0, _mib ~/ 2),
        ),
        for (var i = 0; i < 18; i++) local('$i.txt', '$i'),
      ], progress: progress);

      expect(report.cancelled, isTrue);
      expect(_results(report).take(2), [
        'new.bin: skipped Cancelled',
        'old.txt: done',
      ]);
      expect(
        host.files['/to/old.txt'],
        Uint8List.sublistView(large, 0, _mib ~/ 2),
      );
      expect(host.files, isNot(contains('/to/new.bin')));
      for (final (index, result) in report.results.indexed.skip(2)) {
        expect(
          contentOf(host)['/to/${index - 2}.txt'],
          result.outcome == SftpBatchOutcome.done ? '${index - 2}' : isNull,
        );
      }
      expect(host.files.keys, isNot(contains(contains('.monkeyssh-'))));
      expect(host.directories, {'/', '/home/demo', '/to'});
    });

    for (final replaces in [false, true]) {
      test('a file that another program made meanwhile stays '
          '(plain renames ${replaces ? 'replace' : 'refuse'})', () async {
        final host = emptyHost();
        host.afterWrite = (_) => host.files.putIfAbsent(
          '/to/a.txt',
          () => Uint8List.fromList('theirs'.codeUnits),
        );
        final report = await upload(
          DistantSftpClient(host)..plainRenameReplaces = replaces,
          [local('a.txt', 'ours'), local('b.txt', 'b')],
        );
        expect(_results(report), [
          'a.txt: failed A file with this name is already here',
          'b.txt: done',
        ]);
        expect(contentOf(host), {'/to/a.txt': 'theirs', '/to/b.txt': 'b'});
      });
    }

    test('a file made while a complete one gets its name stays', () async {
      final host = emptyHost();
      final sftp = DistantSftpClient(host);
      sftp.onRequest = (_) {
        // The next request after both files are closed is the first rename.
        if (sftp.openFiles == 0 && host.files.length == 2) {
          host.writeFile('/to/a.txt', 'theirs'.codeUnits);
        }
      };
      final report = await upload(sftp, [
        local('a.txt', 'ours'),
        local('b.txt', 'b'),
      ]);
      expect(_results(report), [
        'a.txt: failed A file with this name is already here',
        'b.txt: done',
      ]);
      expect(contentOf(host), {'/to/a.txt': 'theirs', '/to/b.txt': 'b'});
    });

    for (final handles in [1, 3]) {
      test('goes on with fewer at a time when the server allows $handles '
          'open files', () async {
        final host = emptyHost();
        for (var i = 0; i < 40; i += 2) {
          host.writeFile('/to/$i.txt', 'old'.codeUnits);
        }
        final sftp = DistantSftpClient(host)..maxOpenFiles = handles;
        final report = await upload(sftp, [
          for (var i = 0; i < 40; i++) local('$i.txt', 'new $i'),
        ]);
        expect(report.allDone, isTrue);
        expect(report.warning, isNull);
        expect(contentOf(host), {
          for (var i = 0; i < 40; i++) '/to/$i.txt': 'new $i',
        });
        expect(sftp.openFiles, 0);
      });
    }

    test('what another program did before the second try stays', () async {
      for (final (before, after) in [
        ('old', 'theirs'),
        ('old', null),
        (null, 'theirs'),
      ]) {
        final host = emptyHost();
        if (before != null) host.writeFile('/to/b.txt', before.codeUnits);
        // The first file takes the only handle, so the second one waits.
        host.afterWrite = (_) {
          host.afterWrite = null;
          after == null
              ? host.deleteFile('/to/b.txt')
              : host.writeFile('/to/b.txt', after.codeUnits);
        };
        final report = await upload(DistantSftpClient(host)..maxOpenFiles = 1, [
          local('a.txt', 'a'),
          local('b.txt', 'ours'),
        ]);
        expect(_results(report), [
          'a.txt: done',
          if (before == null)
            'b.txt: failed A file with this name is already here'
          else
            'b.txt: failed The file here has changed',
        ]);
        expect(contentOf(host), {'/to/a.txt': 'a', '/to/b.txt': ?after});
      }
    });

    test('a refused replacement by an empty file is not tried again', () async {
      final folder = await Directory.systemTemp.createTemp('sftp-batch-');
      addTearDown(() => folder.delete(recursive: true));
      final empty = await File('${folder.path}/a').create();
      final host = emptyHost()
        ..posixRename = false
        ..writeFile('/to/a', 'old'.codeUnits);
      var refusals = 0;
      host.onRefusedRename = (_, _) => refusals++;
      final report = await upload(DistantSftpClient(host), [
        // Of unknown size, so nothing says beforehand that it is empty.
        AppPlatformFile(name: 'a', path: empty.path, size: -1),
        local('b', 'b'),
      ]);
      expect(_results(report).first, 'a: failed The server refused it');
      expect(refusals, 1);
      expect(contentOf(host)['/to/a'], 'old');
    });

    test('a connection lost after Cancel is still noticed', () async {
      final host = emptyHost()..writeFile('/to/a', 'old'.codeUnits);
      final sftp = DistantSftpClient(host);
      final progress = SftpBatchProgress(verb: 'Uploading', total: 1);
      host.afterWrite = (_) {
        progress.cancel();
        sftp.drop();
      };
      final report = await upload(sftp, [
        local('a', 'ours'),
      ], progress: progress);
      expect(_results(report), ['a: failed Connection lost']);
      expect(report.unanswered, isTrue);
      expect(report.warning, contains('Temporary files may remain'));
    });

    test('a replaced link is not tried again', () async {
      final host = emptyHost()
        ..directories.add('/real')
        ..writeFile('/real/b.txt', 'old'.codeUnits)
        ..links['/to/b.txt'] = '/real/b.txt'
        // Replacing takes long enough to hold the only handle meanwhile.
        ..writeFile('/to/a.txt', 'old'.codeUnits);
      final sftp = DistantSftpClient(host)..maxOpenFiles = 1;
      host.afterWrite = (_) {
        host
          ..afterWrite = null
          ..writeFile('/real/b.txt', 'theirs'.codeUnits);
      };
      final report = await upload(sftp, [
        local('a.txt', 'a'),
        local('b.txt', 'ours'),
      ]);
      expect(_results(report), [
        'a.txt: done',
        'b.txt: failed The server refused it',
      ]);
      expect(contentOf(host), {'/to/a.txt': 'a', '/real/b.txt': 'theirs'});
    });

    test('a hidden file that cannot be verified is mentioned', () async {
      final host = emptyHost();
      final sftp = DistantSftpClient(host)
        ..handleStatFailure = SftpStatusError(
          SftpStatusCode.permissionDenied,
          'refused',
        );
      final report = await upload(sftp, [local('a', 'one'), local('b', 'two')]);
      expect(report.doneCount, 0);
      expect(host.files.keys, everyElement(contains('/.monkeyssh-upload-')));
      expect(host.files, isNotEmpty);
      expect(report.warning, startsWith('Temporary files may remain'));
    });

    test('a server that breaks off at too many open files takes half as '
        'many', () async {
      Future<SftpBatchReport> attempt(int width) => upload(
        DistantSftpClient(emptyHost())..breaksAtOpenFiles = 12,
        [for (var i = 0; i < 40; i++) local('$i.txt', '$i')],
        width: width,
      );
      final broken = await attempt(sftpBatchWidth);
      expect(broken.unanswered, isTrue);
      expect(broken.warning, startsWith('Temporary files may remain'));
      expect((await attempt(sftpBatchWidth ~/ 2)).allDone, isTrue);
    });

    test('a refused replacement is never retried or moved aside', () async {
      final host = emptyHost()
        ..posixRename = false
        ..writeFile('/to/a.txt', 'old'.codeUnits)
        ..writeFile('/to/b.txt', 'old'.codeUnits);
      host.onRefusedRename = (_, newPath) {
        if (newPath == '/to/a.txt') {
          host.writeFile('/to/a.txt', 'theirs'.codeUnits);
        }
      };
      final report = await upload(DistantSftpClient(host), [
        local('b.txt', 'b'),
        local('a.txt', 'ours'),
      ]);
      expect(_results(report), [
        'b.txt: failed The server refused it',
        'a.txt: failed The server refused it',
      ]);
      expect(contentOf(host), {'/to/a.txt': 'theirs', '/to/b.txt': 'old'});
    });

    test(
      'a host that opens a staging file too broadly receives no bytes',
      () async {
        final host = emptyHost();
        final sftp = DistantSftpClient(host)..ignoresPrivateMode = true;
        final report = await upload(sftp, [
          local('a', 'private'),
          local('b', 'secret'),
        ]);
        expect(report.doneCount, 0);
        expect(host.modeAtFirstWrite, isEmpty);
        expect(host.files, isEmpty);
        expect(sftp.openFiles, 0);
      },
    );

    test('missing attributes cannot authorize replacing a file', () async {
      final host = emptyHost()
        ..omitMetadata = true
        ..writeFile('/to/a', 'old'.codeUnits);
      final report = await upload(DistantSftpClient(host), [
        local('a', 'ours'),
      ]);
      expect(report.doneCount, 0);
      expect(contentOf(host), {'/to/a': 'old'});
    });

    test(
      'a hidden-name refusal does not trigger a write to the final name',
      () async {
        final host = emptyHost();
        final report = await upload(
          DistantSftpClient(host)..refusesTemporaryNames = true,
          [local('a', 'ours'), local('b', 'b')],
        );
        expect(report.doneCount, 0);
        expect(report.firstError, isA<SftpStatusError>());
        expect(report.results.first.detail, 'Permission denied');
        expect(host.files, isEmpty);
      },
    );

    test(
      'a second refusal reports the server error after a serial retry',
      () async {
        final host = emptyHost();
        final report = await upload(DistantSftpClient(host)..maxOpenFiles = 0, [
          local('a', 'ours'),
          local('b', 'b'),
        ]);
        expect(report.firstError, isA<SftpStatusError>());
        expect(report.results.first.detail, 'The server refused it');
        expect(report.doneCount, 0);
        expect(host.files, isEmpty);
      },
    );

    test('goes one at a time on hosts without atomic publication', () async {
      final host = emptyHost();
      final sftp = DistantSftpClient(host)
        ..hardLinks = false
        ..refusesTemporaryNames = true;
      final report = await upload(sftp, [
        for (var i = 0; i < 40; i++) local('$i.txt', '$i'),
      ]);
      expect(report.allDone, isTrue);
      expect(sftp.mostOpenFiles, 1);
      expect(contentOf(host), {
        for (var i = 0; i < 40; i++) '/to/$i.txt': '$i',
      });
    });

    test('uploads where files can be neither renamed nor removed', () async {
      final host = emptyHost();
      final denied = SftpStatusError(
        SftpStatusCode.permissionDenied,
        'refused',
      );
      final sftp = DistantSftpClient(host)
        ..plainRenameFailure = denied
        // ignore: only_throw_errors, dartssh2 models protocol errors this way.
        ..onRemove = () => throw denied;
      final report = await upload(sftp, [
        for (var i = 0; i < 40; i++) local('$i.txt', '$i'),
      ]);
      expect(report.allDone, isTrue);
      expect(report.warning, contains('hidden'));
      expect(report.unanswered, isFalse);
      final content = contentOf(host);
      for (var i = 0; i < 40; i++) {
        expect(content.remove('/to/$i.txt'), '$i');
      }
      // Only those of the first group stay behind.
      expect(content, hasLength(16));
      expect(content.keys, everyElement(startsWith('/to/.monkeyssh-upload-')));
    });

    test('stalled replacement cleanup stops staging later files', () {
      final host = emptyHost()
        ..writeFile('/to/a', [1])
        ..writeFile('/to/b', [2]);
      final sftp = DistantSftpClient(host)..hangRmdir = true;
      _timeFor(() async {
        final report = await upload(sftp, [
          for (final name in ['a', 'b', 'c', 'd']) local(name, name),
        ], width: 2);
        expect(report.allDone, isTrue);
        expect(report.unanswered, isTrue);
        expect(report.warning, contains('hidden'));
        expect(sftp.linksAttempted, 0);
        expect(contentOf(host)['/to/d'], 'd');
      });
    });

    test('a lost cleanup reply leaves published files confirmed', () async {
      final host = emptyHost();
      final sftp = DistantSftpClient(host);
      sftp.onRemove = () async => sftp.drop();
      final report = await upload(sftp, [local('a', 'one'), local('b', 'two')]);
      expect(report.allDone, isTrue);
      expect(report.unconfirmed, isFalse);
      expect(report.unanswered, isTrue);
      expect(report.warning, contains('hidden'));
      expect(contentOf(host)['/to/a'], 'one');
      expect(contentOf(host)['/to/b'], 'two');
    });

    test('a removal that is never answered does not hold up the batch', () {
      final host = emptyHost();
      final sftp = DistantSftpClient(host)
        ..plainRenameFailure = _refusal
        ..onRemove = () => Completer<void>().future;
      final took = _timeFor(() async {
        final report = await upload(sftp, [
          local('a.txt', 'a'),
          local('b.txt', 'b'),
        ]);
        expect(report.allDone, isTrue);
        expect(report.unanswered, isTrue);
        expect(report.unconfirmed, isFalse);
      });
      expect(took, const Duration(seconds: 30));
      expect(contentOf(host), containsPair('/to/a.txt', 'a'));
      expect(contentOf(host), containsPair('/to/b.txt', 'b'));
    });

    group('over 512 kbit/s', () {
      const kib = 1024;
      final names = [for (var i = 0; i < 20; i++) 'file$i'];

      /// Uploads [names], 300 KB each. The server stops after [stopAfter].
      Future<(SftpBatchReport, Duration)> uploadSlowly(
        InMemorySftpClient host, {
        Duration? stopAfter,
      }) async {
        final clock = FakeAsync();
        final disk = DistantSftpClient(host);
        SftpBatchReport? report;
        clock.run((_) {
          final server = SlowSftpServer(disk, bytesPerSecond: 64 * kib);
          if (stopAfter != null) Timer(stopAfter, () => server.silent = true);
          upload(server.client, [
            for (final name in names)
              AppPlatformFile(name: name, bytes: Uint8List(300 * kib)),
          ]).then((value) => report = value);
        });
        while (report == null && clock.elapsed < const Duration(minutes: 10)) {
          clock.elapse(const Duration(seconds: 1));
          // Cancelled streams end outside the fake clock.
          await Future<void>(() {});
        }
        expect(disk.mostOpenFiles, greaterThan(4));
        return (report!, clock.elapsed);
      }

      // Six files share the link, so every request waits behind up to 2 MB of
      // the others. That takes half a minute.
      for (final (what, existing) in [('sent', false), ('replaced', true)]) {
        test('all files are $what', () async {
          final host = emptyHost();
          for (final name in names) {
            if (existing) host.writeFile('/to/$name', [1]);
          }
          final (report, took) = await uploadSlowly(host);
          expect(_results(report), [for (final name in names) '$name: done']);
          expect(report.warning, isNull);
          expect(host.files.keys, unorderedEquals(names.map((n) => '/to/$n')));
          expect(
            host.files.values.map((bytes) => bytes.length),
            everyElement(300 * kib),
          );
          expect(took, lessThan(const Duration(seconds: 120)));
        });
      }

      test('a server that stops ends the batch', () async {
        final (report, took) = await uploadSlowly(
          emptyHost(),
          stopAfter: const Duration(seconds: 40),
        );
        expect(report.doneCount, inInclusiveRange(1, 19));
        expect(report.unanswered, isTrue);
        expect(took, lessThan(const Duration(minutes: 4)));
      });
    });

    for (final posixRename in [true, false]) {
      test('a dropped connection leaves no half written file under its name '
          '(posix-rename: $posixRename)', () async {
        const size = 200 * 1024;
        // Every other file is there already.
        bool existed(int index) => index.isOdd;
        var mostMissing = 0;
        // A refusal never authorizes moving an original aside.
        for (var dropAt = 1; dropAt < (posixRename ? 200 : 400); dropAt += 3) {
          final host = emptyHost()..posixRename = posixRename;
          for (var i = 0; i < 30; i++) {
            if (existed(i)) host.writeFile('/to/$i.bin', 'old'.codeUnits);
          }
          final sftp = DistantSftpClient(host);
          sftp.onRequest = (requests) {
            if (requests == dropAt) sftp.drop();
          };
          final report = await upload(sftp, [
            for (var i = 0; i < 30; i++)
              AppPlatformFile(name: '$i.bin', bytes: Uint8List(size)),
          ]).timeout(const Duration(seconds: 20));
          await pumpEventQueue();

          expect(report.cancelled, isFalse);
          expect(
            report.firstError,
            anyOf([
              isA<SftpAbortError>(),
              isA<RemoteUploadUnconfirmed>(),
              if (!posixRename) isA<SftpStatusError>(),
            ]),
          );
          if (report.firstError is RemoteUploadUnconfirmed) {
            expect(report.warning, contains('check the destination'));
          }
          if ([
            ...host.files.keys,
            ...host.directories,
          ].any((path) => path.contains('/.monkeyssh-'))) {
            expect(
              report.warning,
              contains('hidden names that start with .monkeyssh-'),
              reason: 'drop at $dropAt',
            );
          }
          var missing = 0;
          for (final (index, result) in report.results.indexed) {
            final onHost = host.files['/to/$index.bin'];
            final reason = 'drop at $dropAt, ${result.name}';
            if (result.outcome == SftpBatchOutcome.done) {
              expect(onHost, hasLength(size), reason: reason);
            } else if (onHost != null) {
              expect(
                onHost.length,
                existed(index) ? anyOf(3, size) : size,
                reason: reason,
              );
            } else if (existed(index)) {
              missing++;
            }
          }
          mostMissing = max(mostMissing, missing);
        }
        // Without posix-rename the old file is set aside for a moment, as it
        // always was, but never more than one.
        expect(mostMissing, 0);
      });
    }

    test('random uploads end like one file at a time', () async {
      const names = [
        'x.txt',
        'X.txt',
        'caf\u00e9',
        'cafe\u0301',
        '\u5199\u771f 1.jpg',
        '\u5199\u771f 2.jpg',
        'k',
        '\u212a',
        'a',
        'b',
        'c',
        'd',
      ];
      for (var seed = 0; seed < 150; seed++) {
        final random = Random(seed);
        final fold = random.nextBool() ? _foldLikeMacOs : null;
        final posixRename = random.nextBool();
        final replaces = random.nextBool();
        final noPlainRename = random.nextInt(4) == 0;
        final existing = {
          for (final name in names)
            if (random.nextInt(4) == 0)
              fold?.call('/to/$name') ?? '/to/$name': 'old $name',
        };
        final files = [
          for (var i = 0; i < 1 + random.nextInt(24); i++)
            local(names[random.nextInt(names.length)], 'content $i'),
        ];
        final cancelAt = random.nextInt(4) == 0 ? random.nextInt(90) : -1;
        final dropAt = random.nextInt(4) == 0 ? random.nextInt(90) : -1;
        final failAt = random.nextInt(4) == 0 ? random.nextInt(90) : -1;

        Future<(List<String>, Map<String, String>)> run({
          required int width,
        }) async {
          final host = emptyHost()..posixRename = posixRename;
          existing.forEach(
            (path, text) => host.writeFile(path, utf8.encode(text)),
          );
          final sftp = DistantSftpClient(host, shuffle: Random(seed))
            ..fold = fold
            ..plainRenameReplaces = replaces
            ..plainRenameFailure = noPlainRename
                ? SftpStatusError(SftpStatusCode.permissionDenied, 'refused')
                : null;
          final progress = SftpBatchProgress(verb: '', total: files.length);
          _expectSteadyProgress(progress);
          if (width > 1) {
            sftp.onRequest = (requests) {
              if (requests == cancelAt) progress.cancel();
              if (requests == dropAt) sftp.drop();
              host.writeFailure = requests == failAt
                  ? SftpStatusError(SftpStatusCode.permissionDenied, 'full')
                  : null;
            };
          }
          final report = await upload(
            sftp,
            files,
            progress: progress,
            width: width,
          );
          await pumpEventQueue();
          if (dropAt < 0) {
            // Nothing of the app's own is left behind.
            expect(host.files.keys, isNot(contains(contains('.monkeyssh-'))));
            expect(host.directories, {'/', '/home/demo', '/to'});
          }
          return (_results(report), contentOf(host));
        }

        final (results, content) = await run(width: sftpBatchWidth)
            .timeout(const Duration(seconds: 20));
        final reason = 'seed $seed: $results';
        String key(String name) => fold?.call('/to/$name') ?? '/to/$name';
        final found = content.map(
          (path, text) => MapEntry(fold?.call(path) ?? path, text),
        );
        for (final name in names) {
          // What may be there: an older file, or the content of one that was
          // uploaded under this name, never part of one.
          final tries = [
            for (final (index, file) in files.indexed)
              if (key(file.name) == key(name)) index,
          ];
          final done = tries.where((i) => results[i].endsWith(': done'));
          if (dropAt < 0) {
            expect(
              found[key(name)],
              done.isEmpty ? existing[key(name)] : 'content ${done.last}',
              reason: '$name, $reason',
            );
          } else {
            expect(
              found[key(name)],
              anyOf([
                if (done.isEmpty) existing[key(name)],
                // Published, but the answer was lost.
                for (final i in tries)
                  if (done.isEmpty || i >= done.last) 'content $i',
                // One file by itself is written under its own name.
                if (files.length == 1) '',
              ]),
              reason: '$name, $reason',
            );
          }
        }
        // On a host refusing replacement, different peers are in flight at
        // the time of the refusal. Check their outcomes above. A successful
        // batch must still agree with the serial run byte for byte.
        if (cancelAt < 0 &&
            dropAt < 0 &&
            failAt < 0 &&
            (posixRename || !results.any((r) => r.contains(': failed')))) {
          final (reference, expected) = await run(width: 1);
          expect(results, reference, reason: reason);
          expect(content, expected, reason: reason);
        }
      }
    });
  });

  test('names that a host may take for the same', () {
    for (final (first, second) in [
      ('a.txt', 'a.txt'),
      ('A.TXT', 'a.txt'),
      ('caf\u00e9.txt', 'cafe\u0301.txt'),
      ('CAF\u00c9.txt', 'cafe\u0301.txt'),
      ('\u212a', 'k'),
      ('a\u200db', 'ab'),
      ('a.', 'a'),
      ('a ', 'a'),
      ('LONGFI~1.TXT', 'longfilename.txt'),
      ('\uff11.txt', '1.txt'),
      ('stra\u00dfe', 'strasse'),
      ('\u00e9t\u00e9.txt', 'E\u0301te\u0301.txt'),
      ('\u039f\u03b4\u03cc\u03c2', '\u039f\u03b4\u1f79\u03c3'),
      ('\u30ac', '\u30ab\u3099'),
      ('\uf900', '\u8c48'),
    ]) {
      expect(
        mayBeSameFileName(first, second),
        isTrue,
        reason: '$first $second',
      );
      expect(
        mayBeSameFileName(second, first),
        isTrue,
        reason: '$first $second',
      );
    }
    for (final (first, second) in [
      ('a.txt', 'b.txt'),
      ('IMG_0001.JPG', 'IMG_0002.JPG'),
      ('\u5199\u771f.jpg', '\u753b\u50cf.jpg'),
      (
        '\u041e\u0442\u0447\u0451\u0442.pdf',
        '\u0414\u043e\u0433\u043e\u0432\u043e\u0440.pdf',
      ),
      ('\u00e9t\u00e9', '\u00eat\u00e9'),
      ('a b.txt', 'a_b.txt'),
      ('caf\u00e9 1.txt', 'cafe\u0301 2.txt'),
      ('\u5199\u771f 1.jpg', '\u5199\u771f 2.jpg'),
      ('Screenshot 8.01\u202fPM.png', 'Screenshot 8.02\u202fPM.png'),
    ]) {
      expect(
        mayBeSameFileName(first, second),
        isFalse,
        reason: '$first $second',
      );
    }
  });

  test('random batches end like one file at a time', () async {
    // Paths repeat names across folders, also in another case.
    const folders = ['/a', '/b', '/c'];
    const names = ['x.txt', 'X.txt', 'y.txt', r'z\1.md', 'CON.txt', 'w'];
    for (var seed = 0; seed < 120; seed++) {
      final random = Random(seed);
      final selected = [
        for (final folder in folders)
          for (final name in names) '$folder/$name',
      ]..shuffle(random);
      selected.length = 1 + random.nextInt(selected.length);
      final contents = {
        for (final path in selected)
          path: List.generate(random.nextInt(3000), (_) => random.nextInt(256)),
      };
      final failures = {
        for (final path in selected)
          if (random.nextInt(8) == 0)
            path: SftpStatusError(1 + random.nextInt(8), 'refused'),
      };
      final files = [
        for (final path in selected)
          _file(
            path,
            size: random.nextInt(4) == 0
                ? null
                : contents[path]!.length + random.nextInt(9) * _mib ~/ 2,
          ),
      ];
      final deletes = random.nextBool();
      final maxOpenFiles = random.nextBool() ? null : 1 + random.nextInt(4);
      // Neither, one, or both of these interrupt the batch.
      final cancelAt = random.nextInt(3) == 0 ? random.nextInt(60) : -1;
      final dropAt = random.nextInt(3) == 0 ? random.nextInt(60) : -1;

      Future<(List<String>, Set<String>, Map<int, List<int>>)> run({
        required bool parallel,
        required bool interrupted,
      }) async {
        final host = InMemorySftpClient();
        contents.forEach(host.writeFile);
        final sftp = DistantSftpClient(host, shuffle: Random(seed))
          ..failures.addAll(failures)
          ..maxOpenFiles = maxOpenFiles;
        final progress = SftpBatchProgress(verb: '', total: files.length);
        _expectSteadyProgress(progress);
        var requestsAtCancel = 0;
        if (interrupted) {
          sftp.onRequest = (requests) {
            if (requests == cancelAt) {
              progress.cancel();
              requestsAtCancel = requests;
            }
            if (requests == dropAt) sftp.drop();
          };
        }
        final folder = Directory.systemTemp.createTempSync('sftp-random-');
        try {
          final SftpBatchReport report;
          var saved = const <SftpDownloadedFile>[];
          if (deletes || !parallel) {
            report = await runSftpBatch<RemoteFileSelection>(
              items: files,
              nameOf: (file) => file.remotePath,
              progress: progress,
              width: parallel ? sftpBatchWidth : 1,
              run: (file, index) async {
                if (deletes) return sftp.remove(file.remotePath);
                final local = File('${folder.path}/$index');
                await const RemoteFileService().downloadFile(
                  sftp: sftp,
                  remotePath: file.remotePath,
                  localPath: local.path,
                );
                saved = [
                  ...saved,
                  (index: index, file: local, displayName: file.displayName),
                ];
              },
            );
          } else {
            (report, saved) = await downloadSftpFiles(
              sftp: sftp,
              service: const RemoteFileService(),
              files: files,
              nameOf: (file) => file.remotePath,
              folder: folder,
              progress: progress,
            );
            // Nothing half written, and no two under one name.
            expect(folder.listSync(), hasLength(saved.length));
          }
          expect(report.results, hasLength(files.length));
          if (requestsAtCancel > 0) {
            expect(report.cancelled || report.allDone, isTrue);
            // What was running may delete, or read and close; no more.
            expect(
              sftp.requests - requestsAtCancel,
              lessThanOrEqualTo(sftpBatchWidth * (deletes ? 1 : 5)),
            );
          }
          return (
            _results(report),
            host.files.keys.toSet(),
            {for (final e in saved) e.index: e.file.readAsBytesSync()},
          );
        } finally {
          folder.deleteSync(recursive: true);
        }
      }

      final (results, remaining, saved) = await run(
        parallel: true,
        interrupted: true,
      ).timeout(const Duration(seconds: 20));
      for (final (index, path) in selected.indexed) {
        final reason = 'seed $seed, $path: ${results[index]}';
        final done = results[index] == '$path: done';
        expect(results[index], startsWith('$path: '), reason: reason);
        if (deletes) {
          // A file whose reply was lost may be gone.
          if (done || dropAt < 0) {
            expect(remaining.contains(path), !done, reason: reason);
          }
        } else {
          expect(saved[index], done ? contents[path] : isNull, reason: reason);
          expect(remaining, contains(path), reason: reason);
        }
      }
      if (cancelAt < 0 && dropAt < 0) {
        final reference = await run(parallel: false, interrupted: false);
        expect(results, reference.$1, reason: 'seed $seed');
        expect(remaining, reference.$2, reason: 'seed $seed');
        expect(saved, reference.$3, reason: 'seed $seed');
      }
    }
  });
}
