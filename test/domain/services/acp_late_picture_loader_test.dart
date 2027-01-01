import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:monkeyssh/domain/models/acp_content.dart';
import 'package:monkeyssh/domain/models/acp_late_picture.dart';
import 'package:monkeyssh/domain/models/acp_timeline.dart';
import 'package:monkeyssh/domain/services/acp_late_picture_loader.dart';
import 'package:monkeyssh/domain/services/diagnostics_log_service.dart';
import 'package:monkeyssh/domain/services/user_engagement.dart';

/// Data of a picture, which no compression makes smaller.
String _data(int seed, int size) {
  final random = Random(seed);
  return base64Encode([
    for (var i = 0; i < size ~/ 4 * 3; i++) random.nextInt(256),
  ]);
}

String _hash(String data) => sha256.convert(utf8.encode(data)).toString();

AcpImageContent _late(String data) => AcpImageContent(
  data: '',
  mimeType: 'image/png',
  latePicture: AcpLatePicture(hash: _hash(data), size: data.length, at: 3),
);

AcpImageContent _here(String data) =>
    AcpImageContent(data: data, mimeType: 'image/png');

AcpTimeline _timeline(List<AcpContentBlock> images) => AcpTimeline(
  entries: [
    for (final (index, image) in images.indexed)
      AcpMessageEntry(
        role: AcpMessageRole.user,
        order: index,
        content: [AcpTextContent('Prompt $index'), image],
      ),
  ],
);

/// A host that has pictures, and a chat with some of them.
class _Chat {
  final pictures = <String, String>{};
  final asked = <({String hash, int offset, int limit})>[];
  Duration answersAfter = Duration.zero;

  /// The number of a request that gets no answer.
  int? fails;
  Future<void>? held;
  bool connected = true;
  int underWay = 0;
  int mostUnderWay = 0;
  AcpTimeline timeline = const AcpTimeline.empty();
  int loads = 0;
  final settled = Completer<void>()..complete();
  Future<void>? applied;

  late final loader = AcpLatePictureLoader(
    request: _answer,
    available: () => connected,
    settled: ({required forReuse}) async {
      await settled.future;
      if (forReuse) await applied;
    },
    timeline: () => timeline,
    onLoaded: () => loads++,
    diagnostics: const NoopDiagnosticsLogger(),
    retryDelay: const Duration(milliseconds: 5),
  );

  AcpImageContent add(String data) {
    pictures[_hash(data)] = data;
    return _late(data);
  }

  Future<String> _answer(Map<String, Object?> request) async {
    expect(request['op'], 'picture');
    final wanted = request['picture']! as Map<String, Object?>;
    final hash = wanted['hash']! as String;
    final offset = wanted['offset']! as int;
    final limit = wanted['limit']! as int;
    expect(wanted['at'], 3);
    asked.add((hash: hash, offset: offset, limit: limit));
    if (!connected || asked.length == fails) throw StateError('no answer');
    mostUnderWay = max(mostUnderWay, ++underWay);
    try {
      await Future<void>.delayed(answersAfter);
      await held;
      if (!connected) throw StateError('disconnected');
      final data = pictures[hash];
      return base64Encode(
        gzip.encode(
          utf8.encode(
            jsonEncode({
              'picture': data == null || wanted['size'] != data.length
                  ? {'gone': true}
                  : {
                      'data': data.substring(
                        offset,
                        min(offset + limit, data.length),
                      ),
                    },
            }),
          ),
        ),
      );
    } finally {
      underWay--;
    }
  }

  /// What was asked for, each picture once, in order.
  List<String> get order => asked.map((it) => it.hash).toSet().toList();
}

Future<void> _until(bool Function() done) async {
  final watch = Stopwatch()..start();
  while (!done()) {
    if (watch.elapsed > const Duration(seconds: 20)) fail('It took too long.');
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}

Future<void> _pause() => Future<void>.delayed(const Duration(milliseconds: 60));

void main() {
  late _Chat chat;
  final shown = <AcpLatePicture>[];
  final engagement = UserEngagementMonitor.instance.level;

  void show(AcpImageContent image) {
    shown.add(image.latePicture!..show());
  }

  void hide(AcpImageContent image) {
    shown.remove(image.latePicture!..hide());
  }

  setUp(() => chat = _Chat());
  tearDown(() {
    chat.loader.dispose();
    for (final picture in shown) {
      picture.hide();
    }
    shown.clear();
    engagement.value = UserEngagement.interacting;
  });

  test('gets what is on screen, the newest first, in pieces', () async {
    final data = [for (var i = 0; i < 3; i++) _data(i, 300 * 1024 + 4 * i)];
    final images = data.map(chat.add).toList();
    chat.timeline = _timeline(images);
    show(images.first);
    show(images.last);
    chat.loader.look();
    await _until(() => chat.loads == 1);

    expect(images.last.data, data.last);
    expect(images.first.data, data.first);
    expect(chat.order, [_hash(data.last), _hash(data.first)]);
    expect(images[1].data, isEmpty);
    expect(images[1].latePicture!.isComing, isFalse);
    expect(images.last.toJson(), _here(data.last).toJson());
    expect(chat.mostUnderWay, 2);
    expect(chat.asked.length, greaterThan(4));
    // Each part once.
    for (final (index, picture) in [data.last, data.first].indexed) {
      var end = 0;
      for (final piece in chat.asked.where(
        (it) => it.hash == [_hash(data.last), _hash(data.first)][index],
      )) {
        expect(piece.offset, end);
        end += piece.limit;
      }
      expect(end, picture.length);
    }

    // The other when the reader gets there.
    show(images[1]);
    await _until(() => images[1].data.isNotEmpty);
    expect(images[1].data, data[1]);
  });

  test('asks for nothing that is not on screen', () async {
    final image = chat.add(_data(1, 100 * 1024));
    chat.timeline = _timeline([image]);
    chat.loader.attached();
    await _pause();
    expect(chat.asked, isEmpty);
    expect(image.latePicture!.isComing, isFalse);
  });

  test('stops while the app is in the background', () async {
    final data = _data(1, 600 * 1024);
    final image = chat.add(data);
    chat
      ..timeline = _timeline([image])
      ..answersAfter = const Duration(milliseconds: 20);
    show(image);
    chat.loader.look();
    await _until(() => image.latePicture!.received > 0);
    engagement.value = UserEngagement.away;
    await _until(() => chat.underWay == 0);
    await _pause();
    final asked = chat.asked.length;
    expect(image.latePicture!.isComing, isFalse);
    chat.loader.look();
    await _pause();
    expect(chat.asked, hasLength(asked));

    engagement.value = UserEngagement.watching;
    await _until(() => image.data.isNotEmpty);
    expect(image.data, data);
    // It went on where it was.
    expect(chat.asked[asked].offset, greaterThan(0));
  });

  test('lets the one that came on screen go first', () async {
    final (older, newer) = (_data(1, 500 * 1024), _data(2, 500 * 1024));
    final images = [chat.add(older), chat.add(newer)];
    chat
      ..timeline = _timeline(images)
      ..answersAfter = const Duration(milliseconds: 20);
    show(images.last);
    chat.loader.look();
    await _until(() => images.last.latePicture!.received > 0);
    // The reader scrolls up.
    hide(images.last);
    show(images.first);
    await _until(() => images.first.data.isNotEmpty);
    expect(images.first.data, older);
    expect(images.last.data, isEmpty);
    expect(images.last.latePicture!.isComing, isFalse);
    final kept = images.last.latePicture!.received;
    expect(kept, greaterThan(0));

    // And back down. What is here of it stays.
    final asked = chat.asked.length;
    show(images.last);
    await _until(() => images.last.data.isNotEmpty);
    expect(images.last.data, newer);
    expect(chat.asked[asked].offset, kept);
  });

  test('asks again only for the rest after a lost connection', () async {
    final data = _data(1, 600 * 1024);
    final image = chat.add(data);
    chat
      ..timeline = _timeline([image])
      ..answersAfter = const Duration(milliseconds: 20);
    show(image);
    chat.loader.look();
    await _until(() => image.latePicture!.received > 0);
    chat.connected = false;
    await _until(() => !image.latePicture!.isComing);
    // No wait without an end: nothing goes on until the chat is attached.
    await _pause();
    final asked = chat.asked.length;
    final kept = image.latePicture!.received;
    expect(chat.underWay, 0);
    expect(kept, inExclusiveRange(0, data.length));

    chat.connected = true;
    chat.loader.attached();
    await _until(() => image.data.isNotEmpty);
    expect(image.data, data);
    expect(chat.asked[asked].offset, kept);
  });

  test('a new link starts with small pieces after a fast link', () async {
    final first = chat.add(_data(1, 1200 * 1024));
    chat.timeline = _timeline([first]);
    show(first);
    chat.loader.attached();
    await _until(() => chat.loads == 1);
    final initial = chat.asked.take(2).map((piece) => piece.limit).toList();
    expect(chat.asked.any((piece) => piece.limit > initial.last), isTrue);
    hide(first);

    final next = chat.add(_data(2, 600 * 1024));
    chat
      ..timeline = _timeline([next])
      ..asked.clear();
    show(next);
    chat.loader.attached();
    await _until(() => chat.loads == 2);
    expect(chat.asked.take(2).map((piece) => piece.limit), initial);
  });

  test('a retry waits for an outstanding piece to finish', () async {
    final data = _data(1, 100 * 1024);
    final image = chat.add(data);
    final hold = Completer<void>();
    chat
      ..timeline = _timeline([image])
      ..held = hold.future
      ..fails = 1;
    show(image);
    chat.loader.look();
    try {
      await _until(() => chat.asked.length >= 2);
      await _pause();
      expect(chat.asked, hasLength(2));
    } finally {
      hold.complete();
    }
    await _until(() => image.data.isNotEmpty);
    expect(image.data, data);
    expect(chat.mostUnderWay, lessThanOrEqualTo(2));
  });

  test('asks again for a piece that did not come', () async {
    final data = _data(1, 300 * 1024);
    final image = chat.add(data);
    chat
      ..timeline = _timeline([image])
      ..fails = 3;
    show(image);
    chat.loader.look();
    await _until(() => image.data.isNotEmpty);
    expect(image.data, data);
    // One more was on its way by then.
    expect(chat.asked[4].offset, chat.asked[2].offset);
  });

  test('goes on after what another loader got', () async {
    final data = _data(1, 300 * 1024);
    final image = chat.add(data);
    chat
      ..timeline = _timeline([image])
      ..answersAfter = const Duration(milliseconds: 20);
    show(image);
    chat.loader.look();
    await _until(() => chat.asked.length == 2);
    image.latePicture!.addPiece(data.substring(0, 1000));
    await _until(() => image.data.isNotEmpty || image.latePicture!.isGone);
    expect(image.data, data);
  });

  test('goes on with the pages of the chat it replaces', () async {
    final (kept, missing) = (_data(1, 60 * 1024), _data(2, 60 * 1024));
    final images = [chat.add(kept), chat.add(missing)];
    chat.timeline = _timeline([_here(kept)]);
    final next = _Chat()
      ..pictures.addAll(chat.pictures)
      ..timeline = _timeline([images.first]);
    addTearDown(next.loader.dispose);
    chat
      ..connected = false
      ..loader.addPage(_timeline([images.last]));
    next.loader.continueFrom(chat.loader);
    chat.loader.dispose();
    images.forEach(show);
    next.loader.attached();
    await _until(() => images.every((image) => image.data.isNotEmpty));
    expect([for (final image in images) image.data], [kept, missing]);
    expect(next.order, [_hash(missing)]);
  });

  test('gets a picture once that is on screen twice', () async {
    final data = _data(1, 60 * 1024);
    final images = [chat.add(data), chat.add(data)];
    chat
      ..timeline = _timeline(images)
      ..answersAfter = const Duration(milliseconds: 5);
    images.forEach(show);
    chat.loader.look();
    await _until(() => images.every((image) => image.data.isNotEmpty));
    expect([for (final image in images) image.data], [data, data]);
    expect(chat.asked.map((it) => it.limit).reduce((a, b) => a + b), 60 * 1024);
  });

  test('gives up on requests that fail, until something changes', () async {
    final data = _data(1, 60 * 1024);
    final image = chat.add(data);
    chat
      ..timeline = _timeline([image])
      ..held = Future.error(StateError('no answer'));
    unawaited(chat.held!.catchError((Object _) {}));
    show(image);
    chat.loader.look();
    expect(image.latePicture!.isComing, isTrue);
    await _until(() => !image.latePicture!.isComing);
    expect(image.latePicture!.isMissing, isTrue);
    final asked = chat.asked.length;
    expect(asked, lessThanOrEqualTo(8));
    await _pause();
    expect(chat.asked, hasLength(asked));

    chat.held = null;
    chat.loader.look();
    await _until(() => image.data.isNotEmpty);
    expect(image.data, data);
  });

  test('marks a picture that the host no longer has', () async {
    final (gone, other) = (_data(1, 60 * 1024), _data(2, 60 * 1024));
    final images = [chat.add(other), _late(gone)];
    chat.timeline = _timeline(images);
    images.forEach(show);
    chat.loader.look();
    await _until(() => images.first.data.isNotEmpty);
    expect(images.last.latePicture!.isGone, isTrue);
    expect(images.last.latePicture!.isComing, isFalse);
    expect(images.last.data, isEmpty);
    final asked = chat.asked.length;
    chat.loader.look();
    await _pause();
    expect(chat.asked, hasLength(asked));
  });

  test('takes no other picture for the one it asked for', () async {
    final (data, wrong) = (_data(1, 60 * 1024), _data(2, 60 * 1024));
    final image = chat.add(data);
    chat
      ..pictures[_hash(data)] = wrong
      ..timeline = _timeline([image]);
    show(image);
    chat.loader.look();
    await _until(() => image.latePicture!.isGone);
    expect(image.data, isEmpty);
    expect(chat.loads, 0);
  });

  test('downloads nothing that is on this device', () async {
    final (kept, twice, fresh) = (
      _data(1, 60 * 1024),
      _data(2, 60 * 1024),
      _data(3, 60 * 1024),
    );
    chat.loader.keepPicturesOf(_timeline([_here(kept)]));
    final images = [
      chat.add(kept),
      chat.add(twice),
      _here(twice),
      chat.add(fresh),
      chat.add(fresh),
    ];
    chat.timeline = _timeline(images);
    // Not even what is out of sight waits for that.
    show(images.last);
    chat.loader.attached();
    await _until(() => chat.loads == 1);
    expect(
      [for (final image in images) image.data],
      [kept, twice, twice, fresh, fresh],
    );
    expect(chat.order, [_hash(fresh)]);
  });

  test('an earlier page restores a picture for the next save', () async {
    final data = _data(1, 60 * 1024);
    final image = chat.add(data);
    chat.timeline = _timeline([image]);
    final page = _timeline([_here(data)]);
    chat.loader.addPage(page);
    await _until(() => image.data.isNotEmpty);
    await _pause();
    expect(image.data, data);
    expect(chat.asked, isEmpty);
    expect(chat.loads, 1);
    expect(page.entries, hasLength(1));
  });

  test(
    'waits for replay to be applied before releasing held pictures',
    () async {
      final data = _data(1, 60 * 1024);
      final applied = Completer<void>();
      chat.applied = applied.future;
      chat.loader
        ..keepPicturesOf(_timeline([_here(data)]))
        ..attached();
      await _pause();
      final image = chat.add(data);
      chat.timeline = _timeline([image]);
      show(image);
      applied.complete();
      await _until(() => chat.loads == 1);
      expect(image.data, data);
      expect(chat.asked, isEmpty);
    },
  );

  test('gets the pictures of earlier pages too', () async {
    final data = _data(1, 60 * 1024);
    final image = chat.add(data);
    final page = _timeline([image]);
    show(image);
    chat.loader.addPage(page);
    await _until(() => image.data.isNotEmpty);
    expect(image.data, data);
    expect(page.entries, hasLength(1));
  });

  test(
    'reattaching while an earlier replay fails still gets pictures',
    () async {
      final data = _data(1, 8000);
      final picture = chat.add(data);
      chat.timeline = _timeline([picture]);
      final started = Completer<void>();
      final previous = Completer<void>();
      var calls = 0;
      final loader = AcpLatePictureLoader(
        request: chat._answer,
        available: () => true,
        settled: ({required forReuse}) async {
          if (++calls == 1) {
            started.complete();
            await previous.future;
          }
        },
        timeline: () => chat.timeline,
        onLoaded: () {},
        diagnostics: const NoopDiagnosticsLogger(),
      );
      addTearDown(loader.dispose);
      show(picture);
      loader.attached();
      await started.future;
      loader.attached();
      previous.completeError(StateError('old replay interrupted'));
      await Future<void>.delayed(Duration.zero);
      expect(calls, 2);
      await _until(() => picture.data.isNotEmpty);
      expect(picture.data, data);
    },
  );

  test('waits for the words', () async {
    final image = _late(_data(1, 60 * 1024));
    final settled = Completer<void>();
    final asked = <Object?>[];
    final loader = AcpLatePictureLoader(
      request: (request) async {
        asked.add(request);
        throw StateError('no');
      },
      available: () => true,
      settled: ({required forReuse}) => settled.future,
      timeline: () => _timeline([image]),
      onLoaded: () {},
      diagnostics: const NoopDiagnosticsLogger(),
    );
    addTearDown(loader.dispose);
    show(image);
    loader.look();
    await _pause();
    expect(asked, isEmpty);
    expect(image.latePicture!.isComing, isTrue);
    settled.complete();
    await _until(() => asked.isNotEmpty);
    loader.dispose();
    expect(image.latePicture!.isComing, isFalse);
  });

  group('keeps on its way what suits the link', () {
    // Characters in a second, the round trip in milliseconds, how many
    // characters are to get, how many should be on their way at least, and how
    // many milliseconds one that is asked for may take at most: at first, and
    // later on.
    for (final (name, speed, roundTrip, size, enough, first, later) in [
      ('a slow one', 120 * 1024, 40, 300 * 1024, 24 * 1024, 950, 500),
      ('a fast one', 4000 * 1024, 40, 4000 * 1024, 256 * 1024, 300, 300),
      ('a far one', 1000 * 1024, 250, 2400 * 1024, 300 * 1024, 700, 1050),
      // A lost packet holds the first pieces up, and then they come together.
      ('one that stalls', 160 * 1024, 40, 400 * 1024, 32 * 1024, 1500, 950),
    ]) {
      test(name, () async {
        final begin = DateTime.now();
        var free = begin;
        final data = [for (var i = 0; i < 3; i++) _data(i, size ~/ 12 * 4)];
        final images = data.map(_late).toList();
        var underWay = 0;
        final starts = <int>[];
        final stalls = name == 'one that stalls';
        Future<void>? burst;
        var released = 0;
        final waits = <int>[];
        final limits = <int>[];
        final loader = AcpLatePictureLoader(
          request: (request) async {
            final wanted = request['picture']! as Map<String, Object?>;
            final offset = wanted['offset']! as int;
            final limit = wanted['limit']! as int;
            final from = data.firstWhere((it) => _hash(it) == wanted['hash']);
            limits.add(limit);
            if (underWay++ == 0) starts.add(limits.length);
            final now = DateTime.now();
            final there = now.add(Duration(milliseconds: roundTrip));
            final start = free.isAfter(there) ? free : there;
            free = start.add(Duration(microseconds: limit * 1000000 ~/ speed));
            if (stalls && limits.length <= 2) {
              // One packet releases both replies. Two timers set for the same
              // deadline can run in either order after rounding to milliseconds.
              free = begin.add(const Duration(milliseconds: 1200));
              final wait = free.difference(now);
              waits.add(wait.inMilliseconds);
              burst ??= Future<void>.delayed(wait, () {
                released = underWay;
                underWay = 0;
              });
              await burst;
            } else {
              final wait = free.difference(now);
              waits.add(wait.inMilliseconds);
              await Future<void>.delayed(wait);
              underWay--;
            }
            return base64Encode(
              gzip.encode(
                utf8.encode(
                  jsonEncode({
                    'picture': {'data': from.substring(offset, offset + limit)},
                  }),
                ),
              ),
            );
          },
          available: () => true,
          settled: ({required forReuse}) async {},
          timeline: () => _timeline(images),
          onLoaded: () {},
          diagnostics: const NoopDiagnosticsLogger(),
        );
        addTearDown(loader.dispose);
        images.forEach(show);
        final watch = Stopwatch()..start();
        loader.look();
        await _until(() => images.every((image) => image.data.isNotEmpty));
        expect([for (final image in images) image.data], data);
        // Something said meanwhile waits for what is on its way.
        final reason = '$limits $waits';
        expect(waits.take(4).reduce(max), lessThan(first), reason: reason);
        expect(waits.skip(4).reduce(max), lessThan(later), reason: reason);
        expect(limits.reduce(max), greaterThanOrEqualTo(enough ~/ 2));
        // The link only starts empty at the beginning and immediately
        // after the stalled pair. It stays busy across picture boundaries.
        expect(released, stalls ? 2 : 0, reason: reason);
        expect(starts, [1, if (stalls) 3], reason: reason);
        expect(underWay, 0, reason: reason);
        expect(
          watch.elapsedMilliseconds,
          lessThan(size * 1000 ~/ speed * 2 + 4 * roundTrip + 500),
          reason: '$limits',
        );
      });
    }
  });
}
