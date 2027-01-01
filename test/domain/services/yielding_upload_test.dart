import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/services/yielding_upload.dart';

/// Uploads [size] bytes over a simulated link that carries [rate] bytes a
/// second and answers after [roundTrip], or [laterRoundTrip] from five seconds
/// on.
({Duration took, Duration longestQueue, Uint8List written}) _upload({
  required int size,
  required int rate,
  required Duration roundTrip,
  Duration? laterRoundTrip,
}) {
  final random = Random(1);
  final bytes = Uint8List.fromList(
    List.generate(size, (_) => random.nextInt(256)),
  );
  final written = BytesBuilder();
  var linkFreeAt = Duration.zero;
  var longestQueue = Duration.zero;
  Duration? took;
  fakeAsync((async) {
    final upload = YieldingUpload(bytes, elapsed: () => async.elapsed);
    upload.stream.listen((piece) {
      written.add(piece);
      final total = written.length;
      if (linkFreeAt < async.elapsed) linkFreeAt = async.elapsed;
      linkFreeAt += Duration(microseconds: piece.length * 1000000 ~/ rate);
      final queue = linkFreeAt - async.elapsed;
      if (queue > longestQueue) longestQueue = queue;
      final answer = async.elapsed < const Duration(seconds: 5)
          ? roundTrip
          : laterRoundTrip ?? roundTrip;
      Timer(queue + answer, () {
        upload.received(total);
        if (total == size) took = async.elapsed;
      });
    });
    async.elapse(const Duration(hours: 1));
  });
  expect(written.length, size);
  expect(written.toBytes(), bytes);
  return (took: took!, longestQueue: longestQueue, written: written.toBytes());
}

void main() {
  // The helper compresses to under half, so 1 Mbit/s carries about 300 KB/s.
  test('leaves a slow link free enough for typing', () {
    const size = 13 * 1024 * 1024;
    const rate = 300 * 1000;
    final result = _upload(
      size: size,
      rate: rate,
      roundTrip: const Duration(milliseconds: 150),
    );

    // A key waits for whatever is queued before it. Unpaced, that is 2 MiB:
    // 7 seconds.
    expect(result.longestQueue, lessThan(const Duration(milliseconds: 300)));
    // The upload itself still takes little more than the 45 s it must.
    expect(result.took, lessThan(const Duration(seconds: 50)));
  });

  test('fills a fast link with a long round trip', () {
    final result = _upload(
      size: 13 * 1024 * 1024,
      rate: 50 * 1000 * 1000,
      roundTrip: const Duration(milliseconds: 300),
    );

    // One piece per round trip would take 4 minutes.
    expect(result.took, lessThan(const Duration(seconds: 15)));
  });

  test('keeps filling a link whose round trip grows for good', () {
    final result = _upload(
      size: 13 * 1024 * 1024,
      rate: 300 * 1000,
      roundTrip: const Duration(milliseconds: 50),
      laterRoundTrip: const Duration(milliseconds: 400),
    );

    // One piece per round trip would take 6 minutes.
    expect(result.took, lessThan(const Duration(seconds: 60)));
    expect(result.longestQueue, lessThan(const Duration(milliseconds: 400)));
  });

  test('stops when the upload is cancelled', () async {
    final upload = YieldingUpload(Uint8List(1024 * 1024));
    final pieces = <Uint8List>[];
    final subscription = upload.stream.listen(pieces.add);
    await pumpEventQueue();
    await subscription.cancel();
    upload.received(YieldingUpload.pieceBytes);
    await pumpEventQueue();

    expect(pieces, hasLength(1));
  });

  test('finishes an empty upload', () async {
    expect(await YieldingUpload(Uint8List(0)).stream.toList(), isEmpty);
  });
}
