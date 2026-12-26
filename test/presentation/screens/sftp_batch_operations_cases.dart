import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:monkeyssh/presentation/screens/sftp_batch_operations.dart';
import 'package:path/path.dart' as path;

/// How [report] looks to the user, one entry per file.
List<(String, SftpBatchOutcome, String?)> _shown(SftpBatchReport report) => [
  for (final result in report.results)
    (result.name, result.outcome, result.detail),
];

/// Starts a batch of [count] files that each end when their gate completes.
({
  Future<SftpBatchReport> report,
  SftpBatchProgress progress,
  List<int> started,
  List<Completer<void>> gates,
})
_gatedBatch(
  int count, {
  bool stopOnFailure = false,
  int maxConcurrent = 4,
  int? Function(int item)? sizeOf,
  int maxBytesInFlight = 0,
  Object Function(int item)? targetOf,
}) {
  final progress = SftpBatchProgress(verb: 'Uploading', total: count);
  final started = <int>[];
  final gates = [for (var i = 0; i < count; i++) Completer<void>()];
  final report = runSftpBatch<int>(
    items: [for (var i = 0; i < count; i++) i],
    nameOf: (item) => 'f$item',
    progress: progress,
    stopOnFailure: stopOnFailure,
    maxConcurrent: maxConcurrent,
    sizeOf: sizeOf,
    maxBytesInFlight: maxBytesInFlight,
    targetOf: targetOf,
    run: (item, _) {
      started.add(item);
      return gates[item].future;
    },
  );
  return (report: report, progress: progress, started: started, gates: gates);
}

// ignore: only_throw_errors, dartssh2 models protocol errors this way.
Never _refuse() => throw SftpStatusError(SftpStatusCode.failure, 'Failure');

/// Registers tests from sftp_batch_operations_test.dart.
void registerPresentationScreensSftpBatchOperationsTests() {
  group('sftp_batch_operations', () {
    group('runSftpBatch', () {
      test('records a result for every item and keeps going', () async {
        final progress = SftpBatchProgress(verb: 'Deleting', total: 3);
        final report = await runSftpBatch<String>(
          items: ['a', 'b', 'c'],
          nameOf: (item) => item,
          progress: progress,
          run: (item, _) async {
            if (item == 'b') {
              // ignore: only_throw_errors, dartssh2 models protocol errors this way.
              throw SftpStatusError(SftpStatusCode.permissionDenied, 'denied');
            }
          },
        );

        expect(report.results.map((r) => r.outcome), [
          SftpBatchOutcome.done,
          SftpBatchOutcome.failed,
          SftpBatchOutcome.done,
        ]);
        expect(report.results[1].detail, 'Permission denied');
        expect(report.firstError, isA<SftpStatusError>());
        expect(
          sftpBatchSummary('Deleted', report),
          'Deleted 2 of 3 files. 1 failed.',
        );
      });

      test('stops after a failure when asked', () async {
        final report = await runSftpBatch<String>(
          items: ['a', 'b', 'c'],
          nameOf: (item) => item,
          progress: SftpBatchProgress(verb: 'Uploading', total: 3),
          stopOnFailure: true,
          stoppedDetail: 'Not uploaded',
          run: (item, _) async {
            if (item == 'a') throw TimeoutException('slow');
          },
        );

        expect(report.results.map((r) => (r.outcome, r.detail)), [
          (SftpBatchOutcome.failed, 'Timed out'),
          (SftpBatchOutcome.skipped, 'Not uploaded'),
          (SftpBatchOutcome.skipped, 'Not uploaded'),
        ]);
      });

      test('cancellation skips the current and remaining items', () async {
        final progress = SftpBatchProgress(verb: 'Downloading', total: 3);
        final report = await runSftpBatch<String>(
          items: ['a', 'b', 'c'],
          nameOf: (item) => item,
          progress: progress,
          run: (item, _) async {
            if (item == 'b') {
              progress
                ..cancel()
                ..throwIfCancelled();
            }
          },
        );

        expect(report.cancelled, isTrue);
        expect(report.firstError, isNull);
        expect(report.results.map((r) => (r.outcome, r.detail)), [
          (SftpBatchOutcome.done, null),
          (SftpBatchOutcome.skipped, 'Cancelled'),
          (SftpBatchOutcome.skipped, 'Cancelled'),
        ]);
        expect(
          sftpBatchSummary('Downloaded', report),
          'Downloaded 1 of 3 files. Cancelled.',
        );
      });

      test('items can be skipped or failed with their own reason', () async {
        final report = await runSftpBatch<String>(
          items: ['a', 'b'],
          nameOf: (item) => item,
          progress: SftpBatchProgress(verb: 'Moving', total: 2),
          run: (item, _) async => throw item == 'a'
              ? const SftpBatchItemSkipped('Already in this folder')
              : const SftpBatchItemFailure(
                  'A file with this name is already here',
                ),
        );

        expect(report.results.map((r) => (r.outcome, r.detail)), [
          (SftpBatchOutcome.skipped, 'Already in this folder'),
          (SftpBatchOutcome.failed, 'A file with this name is already here'),
        ]);
        expect(
          sftpBatchSummary('Moved', report),
          'Moved 0 of 2 files. 1 failed, 1 skipped.',
        );
      });

      test('an item that fails with its own reason after Cancel is a '
          'failure', () async {
        final progress = SftpBatchProgress(verb: 'Uploading', total: 3);
        final report = await runSftpBatch<String>(
          items: ['a', 'b', 'c'],
          nameOf: (item) => item,
          progress: progress,
          stopOnFailure: true,
          run: (item, _) async {
            if (item == 'b') {
              progress.cancel();
              throw const SftpBatchItemFailure('Connection lost');
            }
          },
        );

        expect(report.cancelled, isTrue);
        expect(report.firstError, isA<SftpBatchItemFailure>());
        expect(report.results.map((r) => (r.outcome, r.detail)), [
          (SftpBatchOutcome.done, null),
          (SftpBatchOutcome.failed, 'Connection lost'),
          (SftpBatchOutcome.skipped, 'Cancelled'),
        ]);
      });

      test('a batch with only skips does not claim failures', () async {
        final report = await runSftpBatch<String>(
          items: ['a', 'b'],
          nameOf: (item) => item,
          progress: SftpBatchProgress(verb: 'Moving', total: 2),
          run: (item, _) async {
            if (item == 'a') {
              throw const SftpBatchItemSkipped('Already in this folder');
            }
          },
        );

        expect(
          sftpBatchSummary('Moved', report),
          'Moved 1 of 2 files. 1 skipped.',
        );
      });
    });

    group('runSftpBatch with several files at once', () {
      test('reports the same as one at a time, on random batches', () async {
        for (var seed = 0; seed < 200; seed++) {
          final random = Random(seed);
          final count = random.nextInt(50);
          final kinds = [for (var i = 0; i < count; i++) random.nextInt(8)];
          final waits = [for (var i = 0; i < count; i++) random.nextInt(5)];
          final sizes = [
            for (var i = 0; i < count; i++)
              if (random.nextInt(9) == 0) null else random.nextInt(400),
          ];
          final targets = [for (var i = 0; i < count; i++) random.nextInt(20)];
          final cancelAt = seed % 3 == 0 ? random.nextInt(count + 1) : -1;
          final stopOnFailure = seed.isOdd;
          Future<(SftpBatchReport, Set<int>)> go(int maxConcurrent) async {
            final progress = SftpBatchProgress(verb: 'x', total: count);
            var fraction = 0.0;
            var ended = 0;
            progress.addListener(() {
              expect(progress.fraction, greaterThanOrEqualTo(fraction));
              expect(progress.endedCount, greaterThanOrEqualTo(ended));
              fraction = progress.fraction;
              ended = progress.endedCount;
            });
            final completed = <int>{};
            final running = <int>{};
            final report = await runSftpBatch<int>(
              items: [for (var i = 0; i < count; i++) i],
              nameOf: (item) => '$item',
              progress: progress,
              stopOnFailure: stopOnFailure,
              maxConcurrent: maxConcurrent,
              maxBytesInFlight: 1000,
              sizeOf: (item) => sizes[item],
              targetOf: (item) => targets[item],
              retryRefused: true,
              run: (item, _) async {
                expect(progress.cancelRequested, isFalse);
                running.add(item);
                expect(running.length, lessThanOrEqualTo(maxConcurrent));
                if (running.length > 1) {
                  expect(
                    running.fold(0, (sum, i) => sum + (sizes[i] ?? 1001)),
                    lessThanOrEqualTo(1000),
                  );
                }
                expect(
                  running.map((i) => targets[i]).toSet().length,
                  running.length,
                );
                for (var step = 0; step < waits[item]; step++) {
                  await Future<void>.value();
                  progress.updateBytes(item, step * 100);
                }
                running.remove(item);
                if (item == cancelAt) progress.cancel();
                if (kinds[item] == 0) throw SftpBatchItemFailure('no $item');
                if (kinds[item] == 1) throw const SftpBatchItemSkipped('skip');
                if (kinds[item] == 2) _refuse();
                completed.add(item);
              },
            );
            // Nothing outlives the batch.
            expect(running, isEmpty);
            if (report.allDone) expect(progress.fraction, 1);
            return (report, completed);
          }

          final (one, _) = await go(1);
          final (several, completed) = await go(16);
          expect(
            [for (final result in several.results) result.name],
            [for (var i = 0; i < count; i++) '$i'],
          );
          // Exactly the files that completed are called done.
          expect(
            {
              for (final (index, result) in several.results.indexed)
                if (result.outcome == SftpBatchOutcome.done) index,
            },
            completed,
            reason: 'seed $seed',
          );
          if (cancelAt < 0) {
            expect(several.firstError == null, one.firstError == null);
            if (!stopOnFailure) {
              expect(_shown(several), _shown(one), reason: 'seed $seed');
            }
          }
        }
      });

      test('Cancel starts nothing more and keeps files that finish', () async {
        final batch = _gatedBatch(10);
        expect(batch.started, [0, 1, 2, 3]);
        batch.gates[1].complete();
        await pumpEventQueue();
        expect(batch.started, [0, 1, 2, 3, 4]);

        batch.progress.cancel();
        batch.gates[0].complete();
        batch.gates[2].completeError(const SftpBatchCancelledException());
        batch.gates[3].completeError(const SftpBatchItemFailure('broke'));
        batch.gates[4].complete();
        final report = await batch.report;

        expect(batch.started, [0, 1, 2, 3, 4]);
        expect(report.cancelled, isTrue);
        expect(_shown(report), [
          ('f0', SftpBatchOutcome.done, null),
          ('f1', SftpBatchOutcome.done, null),
          ('f2', SftpBatchOutcome.skipped, 'Cancelled'),
          ('f3', SftpBatchOutcome.failed, 'broke'),
          ('f4', SftpBatchOutcome.done, null),
          for (var i = 5; i < 10; i++)
            ('f$i', SftpBatchOutcome.skipped, 'Cancelled'),
        ]);
      });

      test(
        'the first file runs alone when a failure stops the batch',
        () async {
          final batch = _gatedBatch(6, stopOnFailure: true);
          expect(batch.started, [0]);
          batch.gates[0].completeError(TimeoutException('slow'));
          expect(_shown(await batch.report), [
            ('f0', SftpBatchOutcome.failed, 'Timed out'),
            for (var i = 1; i < 6; i++)
              ('f$i', SftpBatchOutcome.skipped, 'Not attempted'),
          ]);
        },
      );

      test('a failure lets started files end and starts no others', () async {
        final batch = _gatedBatch(8, stopOnFailure: true);
        batch.gates[0].complete();
        await pumpEventQueue();
        expect(batch.started, [0, 1, 2, 3, 4]);
        batch.gates[2].completeError(TimeoutException('slow'));
        await pumpEventQueue();
        batch.gates[1].complete();
        batch.gates[3].complete();
        batch.gates[4].complete();
        final report = await batch.report;
        expect(batch.started, [0, 1, 2, 3, 4]);
        expect(report.cancelled, isFalse);
        expect(_shown(report), [
          ('f0', SftpBatchOutcome.done, null),
          ('f1', SftpBatchOutcome.done, null),
          ('f2', SftpBatchOutcome.failed, 'Timed out'),
          ('f3', SftpBatchOutcome.done, null),
          ('f4', SftpBatchOutcome.done, null),
          for (var i = 5; i < 8; i++)
            ('f$i', SftpBatchOutcome.skipped, 'Not attempted'),
        ]);
      });

      test('large files and files of unknown size run alone', () async {
        final sizes = [10, 100, null, 40, 60, 1];
        final batch = _gatedBatch(
          6,
          maxBytesInFlight: 100,
          sizeOf: (item) => sizes[item],
        );
        expect(batch.started, [0]);
        for (final (item, startedThen) in [
          (0, [0, 1]),
          (1, [0, 1, 2]),
          (2, [0, 1, 2, 3, 4]),
        ]) {
          batch.gates[item].complete();
          await pumpEventQueue();
          expect(batch.started, startedThen);
        }
        batch.gates[3].complete();
        await pumpEventQueue();
        batch.gates[4].complete();
        batch.gates[5].complete();
        expect((await batch.report).allDone, isTrue);
      });

      test('files with one target run in order', () async {
        final batch = _gatedBatch(3, targetOf: (item) => item == 2 ? 'b' : 'a');
        expect(batch.started, [0]);
        batch.gates[0].complete();
        await pumpEventQueue();
        expect(batch.started, [0, 1, 2]);
        batch.gates[1].complete();
        batch.gates[2].complete();
        expect((await batch.report).allDone, isTrue);
      });

      test('a server with few file handles slows the batch down instead of '
          'failing it', () async {
        var open = 0;
        var refusals = 0;
        var peakAfterRefusals = 0;
        final progress = SftpBatchProgress(verb: 'Downloading', total: 60);
        final report = await runSftpBatch<int>(
          items: [for (var i = 0; i < 60; i++) i],
          nameOf: (item) => '$item',
          progress: progress,
          stopOnFailure: true,
          maxConcurrent: 16,
          retryRefused: true,
          run: (item, _) async {
            await Future<void>.value();
            if (open == 3) {
              refusals++;
              _refuse();
            }
            open++;
            if (item > 40) peakAfterRefusals = max(peakAfterRefusals, open);
            await pumpEventQueue(times: 3);
            open--;
          },
        );
        expect(report.allDone, isTrue, reason: '${report.firstError}');
        expect(refusals, lessThan(25));
        expect(peakAfterRefusals, 2);
      });

      test(
        'a file the server refuses for good fails after one more try',
        () async {
          final tries = <int>[];
          final report = await runSftpBatch<int>(
            items: [0, 1, 2, 3],
            nameOf: (item) => '$item',
            progress: SftpBatchProgress(verb: 'Deleting', total: 4),
            retryRefused: true,
            maxConcurrent: 4,
            run: (item, _) async {
              tries.add(item);
              await Future<void>.value();
              if (item == 1) _refuse();
            },
          );
          expect(tries, [0, 1, 2, 3, 1]);
          expect(_shown(report), [
            ('0', SftpBatchOutcome.done, null),
            ('1', SftpBatchOutcome.failed, 'The server refused it'),
            ('2', SftpBatchOutcome.done, null),
            ('3', SftpBatchOutcome.done, null),
          ]);
        },
      );

      test('a refusal without another try stays in the report', () async {
        for (final cancel in [true, false]) {
          final progress = SftpBatchProgress(verb: 'Uploading', total: 5);
          final gates = [for (var i = 0; i < 5; i++) Completer<void>()];
          final batch = runSftpBatch<int>(
            items: [0, 1, 2, 3, 4],
            nameOf: (item) => '$item',
            progress: progress,
            maxConcurrent: 3,
            stopOnFailure: true,
            retryRefused: true,
            run: (item, _) => gates[item].future,
          );
          gates[0].complete();
          await pumpEventQueue();
          gates[1].completeError(
            SftpStatusError(SftpStatusCode.failure, 'Failure'),
          );
          await pumpEventQueue();
          if (cancel) {
            progress.cancel();
            gates[2].complete();
          } else {
            gates[2].completeError(TimeoutException('slow'));
          }
          gates[3].complete();
          final report = await batch;
          expect(report.firstError, isNotNull);
          expect(_shown(report), [
            ('0', SftpBatchOutcome.done, null),
            ('1', SftpBatchOutcome.failed, 'The server refused it'),
            if (cancel)
              ('2', SftpBatchOutcome.done, null)
            else
              ('2', SftpBatchOutcome.failed, 'Timed out'),
            ('3', SftpBatchOutcome.done, null),
            (
              '4',
              SftpBatchOutcome.skipped,
              cancel ? 'Cancelled' : 'Not attempted',
            ),
          ]);
        }
      });

      test('without retryRefused a refused file is tried once', () async {
        final tries = <int>[];
        final report = await runSftpBatch<int>(
          items: [0, 1, 2],
          nameOf: (item) => '$item',
          progress: SftpBatchProgress(verb: 'Deleting', total: 3),
          maxConcurrent: 4,
          run: (item, _) async {
            tries.add(item);
            await Future<void>.value();
            if (item == 1) _refuse();
          },
        );
        expect(tries, [0, 1, 2]);
        expect(report.doneCount, 2);
      });

      test('a file that must run alone keeps its place', () async {
        final started = <int>[];
        var running = 0;
        final report = await runSftpBatch<int>(
          items: [0, 1, 2, 3],
          nameOf: (item) => '$item',
          progress: SftpBatchProgress(verb: 'Uploading', total: 4),
          maxConcurrent: 4,
          mustRunAlone: (item) => item == 1,
          run: (item, _) async {
            started.add(item);
            running++;
            if (item == 1) expect(running, 1);
            await pumpEventQueue(times: 2);
            if (item == 1) expect(running, 1);
            running--;
          },
        );
        expect(started, [0, 1, 2, 3]);
        expect(report.allDone, isTrue);
      });

      test('a file can ask to run alone', () async {
        var running = 0;
        var asked = false;
        final report = await runSftpBatch<int>(
          items: [0, 1, 2, 3, 4],
          nameOf: (item) => '$item',
          progress: SftpBatchProgress(verb: 'Uploading', total: 5),
          maxConcurrent: 2,
          run: (item, _) async {
            if (item == 1 && !asked) {
              asked = true;
              throw const SftpBatchRunAloneException();
            }
            running++;
            if (item == 1) expect(running, 1);
            await pumpEventQueue(times: 2);
            if (item == 1) expect(running, 1);
            running--;
          },
        );
        expect(report.allDone, isTrue);
      });
    });

    test('upload targets that may be one file on a host share a key', () {
      expect(
        sftpUploadTargetKeys(['Notes.TXT', 'notes.txt', 'notes.txt.', 'b']),
        ['notes.txt', 'notes.txt', 'notes.txt', 'b'],
      );
      for (final (first, second) in [
        ('caf\u00e9.txt', 'cafe\u0301.txt'),
        ('\u1f71.txt', '\u03ac.txt'),
        ('\u212b.txt', '\u00e5.txt'),
        ('\u212a.txt', 'k.txt'),
        ('\u1fef.txt', '`.txt'),
        ('stra\u00dfe', 'STRASSE'),
      ]) {
        final [a, b, other] = sftpUploadTargetKeys([first, second, 'c.txt']);
        expect(a, b, reason: '$first $second');
        expect(a, isNot(other));
      }
      expect(
        sftpUploadTargetKeys([
          '\u5199\u771f.jpg',
          '\u65c5\u884c.jpg',
          'caf\u00e9.txt',
          'cafe.txt',
        ]).toSet(),
        hasLength(4),
      );
    });

    test('an entry is the same only while nothing about it changed', () {
      SftpFileAttrs entry({
        int size = 5,
        int mode = 0x81A4,
        int time = 100,
        int user = 1000,
        int group = 1000,
      }) => SftpFileAttrs(
        size: size,
        mode: SftpFileMode.value(mode),
        modifyTime: time,
        userID: user,
        groupID: group,
      );
      expect(isSameSftpEntry(entry(), entry()), isTrue);
      expect(isSameSftpEntry(null, null), isTrue);
      expect(isSameSftpEntry(entry(), null), isFalse);
      expect(isSameSftpEntry(null, entry()), isFalse);
      for (final changed in [
        entry(size: 6),
        entry(mode: 0x8180),
        entry(time: 101),
        entry(user: 1001),
        entry(group: 1001),
      ]) {
        expect(isSameSftpEntry(entry(), changed), isFalse);
      }
    });

    test('progress with several files never goes backwards', () {
      final progress = SftpBatchProgress(verb: 'Uploading', total: 4)
        ..start(0, 'a', totalBytes: 100)
        ..start(1, 'b', totalBytes: 100)
        ..updateBytes(1, 100);
      expect(progress.currentName, 'a');
      expect(progress.endedCount, 0);
      expect(progress.fraction, closeTo(0.25, 0.001));
      progress.end(1, again: true);
      expect(progress.fraction, closeTo(0.25, 0.001));
      progress
        ..updateBytes(0, 100)
        ..end(0);
      expect(progress.endedCount, 1);
      progress.start(1, 'b', totalBytes: 100);
      expect(progress.currentName, 'b');
      expect(progress.fraction, closeTo(0.25, 0.001));
    });

    test('progress counts bytes of the current item', () {
      final progress = SftpBatchProgress(verb: 'Uploading', total: 2)
        ..start(0, 'a')
        ..end(0)
        ..start(1, 'b', totalBytes: 100)
        ..updateBytes(1, 50);
      expect(progress.fraction, closeTo(0.75, 0.001));

      var cancelled = 0;
      final remove = progress.onCancel(() => cancelled++);
      progress.cancel();
      remove();
      progress.cancel();
      expect(cancelled, 1);
      expect(
        progress.throwIfCancelled,
        throwsA(isA<SftpBatchCancelledException>()),
      );
    });

    testWidgets('results list every file with a text status', (tester) async {
      const report = SftpBatchReport([
        SftpBatchItemResult('a.txt', SftpBatchOutcome.done),
        SftpBatchItemResult(
          'b.txt',
          SftpBatchOutcome.failed,
          detail: 'Permission denied',
        ),
        SftpBatchItemResult(
          'c.txt',
          SftpBatchOutcome.skipped,
          detail: 'Cancelled',
        ),
      ]);
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => showSftpBatchResults(
                context,
                title: 'Delete results',
                report: report,
              ),
              child: const Text('show'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('show'));
      await tester.pumpAndSettle();

      expect(find.text('Delete results'), findsOneWidget);
      expect(find.text('Done'), findsOneWidget);
      expect(find.text('Failed: Permission denied'), findsOneWidget);
      expect(find.text('Skipped: Cancelled'), findsOneWidget);
      expect(
        find.bySemanticsLabel('b.txt, Failed: Permission denied'),
        findsOne,
      );
    });

    testWidgets('the progress bar cancels and shows the current file', (
      tester,
    ) async {
      final progress = SftpBatchProgress(verb: 'Uploading', total: 3)
        ..start(0, 'first.txt')
        ..end(0)
        ..start(1, 'second.txt');
      addTearDown(progress.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            bottomNavigationBar: SftpBatchProgressBar(progress: progress),
          ),
        ),
      );

      expect(find.text('uploading 2 of 3'), findsOneWidget);
      expect(find.text('second.txt'), findsOneWidget);
      expect(
        tester.getSize(find.widgetWithText(OutlinedButton, 'Cancel')).height,
        greaterThanOrEqualTo(48),
      );
      expect(
        tester.getSemantics(find.text('uploading 2 of 3')),
        isSemantics(isLiveRegion: true),
      );
      await tester.tap(find.text('Cancel'));
      await tester.pump();

      expect(progress.cancelRequested, isTrue);
      expect(find.text('cancelling'), findsOneWidget);
      expect(find.text('Cancelling…'), findsOneWidget);
    });

    testWidgets('a file that must finish says Cancel waits for it', (
      tester,
    ) async {
      final progress = SftpBatchProgress(verb: 'Uploading', total: 2)
        ..start(0, 'notes.txt')
        ..finishAfterCancel(0)
        ..cancel();
      addTearDown(progress.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            bottomNavigationBar: SftpBatchProgressBar(progress: progress),
          ),
        ),
      );
      expect(find.text('cancelling after this file'), findsOneWidget);

      progress
        ..end(0)
        ..start(1, 'next.txt');
      await tester.pump();
      expect(find.text('cancelling'), findsOneWidget);
    });

    testWidgets('Cancel names how many files it waits for', (tester) async {
      final progress = SftpBatchProgress(verb: 'Uploading', total: 9)
        ..start(0, 'new.txt')
        ..start(1, 'notes.txt')
        ..start(2, 'plan.txt')
        ..finishAfterCancel(1)
        ..finishAfterCancel(2);
      addTearDown(progress.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            bottomNavigationBar: SftpBatchProgressBar(progress: progress),
          ),
        ),
      );
      expect(find.text('uploading 1 of 9'), findsOneWidget);
      expect(find.text('new.txt'), findsOneWidget);

      progress.cancel();
      await tester.pump();
      expect(find.text('cancelling after 2 files'), findsOneWidget);
      expect(find.text('notes.txt'), findsOneWidget);
      progress.end(1);
      await tester.pump();
      expect(find.text('cancelling after this file'), findsOneWidget);
      expect(find.text('plan.txt'), findsOneWidget);
    });

    test('file name lists stop after a few names', () {
      expect(describeSftpFileNames(['a.txt']), 'a.txt');
      expect(describeSftpFileNames(['a', 'b', 'c']), 'a, b, c');
      expect(
        describeSftpFileNames(['a', 'b', 'c', 'd', 'e']),
        'a, b, c and 2 more',
      );
    });

    testWidgets('the move bar names the files it carries', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            bottomNavigationBar: SftpMoveBar(
              fileNames: const ['README.md', 'notes.txt'],
              onCancel: () {},
              onMoveHere: () {},
            ),
          ),
        ),
      );
      expect(find.text('move 2 files'), findsOneWidget);
      expect(find.text('README.md, notes.txt'), findsOneWidget);
      expect(
        find.text('Open the destination folder, then tap Move here.'),
        findsOneWidget,
      );
    });

    testWidgets('tablet panels keep their actions to one side', (tester) async {
      tester.view
        ..physicalSize = const Size(1024, 1366)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final progress = SftpBatchProgress(verb: 'Uploading', total: 1)
        ..start(0, 'a.txt');
      addTearDown(progress.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            bottomNavigationBar: SftpBatchProgressBar(progress: progress),
          ),
        ),
      );

      final cancel = find.widgetWithText(OutlinedButton, 'Cancel');
      expect(tester.getSize(cancel).width, lessThanOrEqualTo(480));
      // Trailing edge of the 960 px panel, which is centred on the screen.
      expect(tester.getTopRight(cancel).dx, closeTo(1024 - 32 - 16, 1));
    });

    testWidgets('reduced motion drops the indeterminate bar', (tester) async {
      final progress = SftpBatchProgress(
        verb: 'Extracting',
        total: 1,
        cancellable: false,
        indeterminate: true,
      )..start(0, 'site.zip');
      addTearDown(progress.dispose);
      Widget build({required bool reduceMotion}) => MediaQuery(
        data: MediaQueryData(disableAnimations: reduceMotion),
        child: MaterialApp(
          home: Scaffold(
            bottomNavigationBar: SftpBatchProgressBar(progress: progress),
          ),
        ),
      );

      await tester.pumpWidget(build(reduceMotion: false));
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      expect(find.text('extracting'), findsOneWidget);

      await tester.pumpWidget(build(reduceMotion: true));
      expect(find.byType(LinearProgressIndicator), findsNothing);
      expect(find.text('Cancel'), findsNothing);
    });

    group('local export names', () {
      test('POSIX names that Windows reads as paths stay one entry', () {
        expect(safeLocalFileName(r'..\escaped.txt'), '.._escaped.txt');
        expect(safeLocalFileName(r'C:\Windows\x.dll'), 'C__Windows_x.dll');
        expect(safeLocalFileName('a/b'), 'a_b');
        expect(safeLocalFileName('..'), 'file');
        expect(safeLocalFileName('notes. '), 'notes');
        expect(safeLocalFileName('CON.txt'), '_CON.txt');
        expect(safeLocalFileName('COM¹'), '_COM¹');
        expect(safeLocalFileName('lpt³.log'), '_lpt³.log');
        expect(safeLocalFileName('COM10'), 'COM10');
        expect(safeLocalFileName('what?.md'), 'what_.md');
      });

      test('export paths stay inside the chosen Windows folder', () {
        const directory = r'C:\Users\me\Downloads';
        for (final name in [
          r'..\escaped.txt',
          r'..\..\Windows\system.ini',
          r'C:\autoexec.bat',
          r'\\server\share\x',
          'a:b',
        ]) {
          final result = freeLocalExportPath(
            directory,
            name,
            context: path.windows,
            exists: (_) => false,
          );
          expect(
            path.windows.isWithin(directory, result),
            isTrue,
            reason: '$name -> $result',
          );
          expect(path.windows.dirname(result), directory, reason: name);
        }
      });

      test('a name taken after the check is never replaced', () {
        final directory = Directory.systemTemp.createTempSync('sftp-export-');
        addTearDown(() => directory.deleteSync(recursive: true));
        File(path.join(directory.path, 'a.txt')).writeAsStringSync('mine');

        // A stale check reports the name free, as when another program
        // writes it between the check and the copy.
        final first = reserveLocalExportPath(
          directory.path,
          'a.txt',
          exists: (_) => false,
        );
        final second = reserveLocalExportPath(directory.path, 'a.txt');

        expect(path.basename(first), 'a (2).txt');
        expect(path.basename(second), 'a (3).txt');
        expect(
          File(path.join(directory.path, 'a.txt')).readAsStringSync(),
          'mine',
        );
        expect(File(first).lengthSync(), 0);
      });

      test('export paths never reuse a taken name', () {
        final taken = {'/out/README.md', '/out/README (2).md'};
        expect(
          freeLocalExportPath(
            '/out',
            'README.md',
            context: path.posix,
            exists: taken.contains,
          ),
          '/out/README (3).md',
        );
      });
    });

    testWidgets('large text puts the selection actions on two rows', (
      tester,
    ) async {
      Widget build(double scale) => MediaQuery(
        data: MediaQueryData(
          size: const Size(390, 844),
          textScaler: TextScaler.linear(scale),
        ),
        child: MaterialApp(
          home: Scaffold(
            bottomNavigationBar: SftpBatchSelectionBar(
              selectedCount: 2,
              onDone: () {},
              onDownload: () {},
              onMove: () {},
              onDelete: () {},
            ),
          ),
        ),
      );
      double rowOf(String label) => tester.getCenter(find.text(label)).dy;

      await tester.pumpWidget(build(1));
      expect(rowOf('Download'), rowOf('Done'));

      await tester.pumpWidget(build(2));
      expect(rowOf('Download'), rowOf('Move'));
      expect(rowOf('Delete'), greaterThan(rowOf('Download')));
      expect(tester.takeException(), isNull);
    });

    testWidgets('large text wraps panel instructions instead of cutting them', (
      tester,
    ) async {
      tester.view
        ..physicalSize = const Size(320, 640)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MediaQuery(
          data: const MediaQueryData(
            size: Size(320, 640),
            textScaler: TextScaler.linear(2),
          ),
          child: MaterialApp(
            home: Scaffold(
              bottomNavigationBar: SftpBatchSelectionBar(
                selectedCount: 2,
                onDone: () {},
                onDownload: () {},
                onMove: () {},
                onDelete: () {},
              ),
            ),
          ),
        ),
      );

      final summary = tester.renderObject<RenderParagraph>(
        find.text('Selections stay as you open other folders.'),
      );
      expect(summary.didExceedMaxLines, isFalse);
    });
  });
}
