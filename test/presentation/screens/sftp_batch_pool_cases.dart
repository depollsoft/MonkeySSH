import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:dartssh2/dartssh2.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/domain/services/remote_file_service.dart';
import 'package:monkeyssh/presentation/screens/sftp_batch_operations.dart';
import 'package:monkeyssh/presentation/screens/sftp_browser_logic.dart';
import 'package:path/path.dart' as p;

import '../../helpers/distant_sftp.dart';
import '../../helpers/in_memory_sftp.dart';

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

    test('keeps to 4 MiB at once, and large files to themselves', () async {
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
      expect(batch.running, [for (var i = 0; i < 4; i++) 'mib$i']);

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
        final batch = _GatedBatch(['a', 'b'], sizeOf: (_, _) => 3 * _mib);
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
