import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../models/acp_content.dart';
import '../models/acp_json.dart';
import '../models/acp_late_picture.dart';
import '../models/acp_timeline.dart';
import '../models/acp_updates.dart';
import 'acp_history_pages.dart';
import 'diagnostics_log_service.dart';
import 'user_engagement.dart';

/// The pictures of [timeline], the newest first.
Iterable<AcpImageContent> acpTimelinePictures(AcpTimeline timeline) sync* {
  for (final entry in timeline.entries.reversed) {
    switch (entry) {
      case AcpMessageEntry(:final content):
        yield* content.reversed.whereType<AcpImageContent>();
      case AcpToolCallEntry(:final content):
        for (final item in content.reversed) {
          if (item case AcpToolContentBlock(
            content: final AcpImageContent image,
          )) {
            yield image;
          }
        }
      default:
        break;
    }
  }
}

/// Gets the pictures of one chat that the host sends after the words around
/// them.
///
/// It asks only for those that are on screen, and only while the app is, from
/// the newest on, and in pieces. A piece takes a part of a
/// second, so what the agent says meanwhile comes between two of them. What is
/// here of a picture stays when the connection drops or it leaves the screen,
/// and only the rest is asked for again.
class AcpLatePictureLoader {
  /// Creates a loader for the chat that [timeline] returns.
  ///
  /// It asks with [request] while [available], once [settled] completes, and
  /// calls [onLoaded] when it has got what it could. For reuse, [settled]
  /// must wait for replayed messages to reach the timeline as well.
  AcpLatePictureLoader({
    required Future<String> Function(AcpJsonMap request) request,
    required bool Function() available,
    required Future<void> Function({required bool forReuse}) settled,
    required AcpTimeline Function() timeline,
    required void Function() onLoaded,
    DiagnosticsLogger? diagnostics,
    this.retryDelay = const Duration(seconds: 1),
  }) : _request = request,
       _available = available,
       _settled = settled,
       _timeline = timeline,
       _onLoaded = onLoaded,
       _diagnostics = diagnostics ?? DiagnosticsLogService.instance {
    AcpLatePicture.missed.addListener(look);
    _engagement.addListener(_onEngagement);
  }

  final Future<String> Function(AcpJsonMap request) _request;
  final bool Function() _available;
  final Future<void> Function({required bool forReuse}) _settled;
  final AcpTimeline Function() _timeline;
  final void Function() _onLoaded;
  final DiagnosticsLogger _diagnostics;

  /// How long after a failed request the next one may go out. Each failure in a
  /// row doubles it.
  final Duration retryDelay;

  /// Failures in a row after which it takes a new connection or another picture
  /// for it to go on.
  static const _maxFailures = 4;

  /// Bounds of what is on its way at once, in two pieces.
  static const _minWindow = 16 * 1024;
  static const _initialWindow = 96 * 1024;
  static const _maxWindow = 512 * 1024;

  /// The first piece. It is there as soon as anything can be, and so says how
  /// long a round trip takes.
  static const _firstPiece = 8 * 1024;

  /// How many seconds a piece may take from its request on. What the agent says
  /// meanwhile waits for as long. On a far link that is some round trips, or
  /// the link would stand still between two pieces.
  static const _wait = 0.3;
  static const _longestWait = 1.0;
  static const _roundTrips = 3;

  final _clock = Stopwatch()..start();
  var _window = _initialWindow;
  var _link = 0;
  var _underWay = 0;
  double? _roundTrip;

  final _engagement = UserEngagementMonitor.instance.level;
  var _away = UserEngagementMonitor.instance.level.value == UserEngagement.away;

  final _pagePictures = <WeakReference<AcpImageContent>>[];
  var _held = const <AcpImageContent>[];
  var _coming = <AcpLatePicture>{};
  var _running = false;
  var _again = false;
  var _attached = false;
  var _failures = 0;
  Completer<void>? _resting;
  var _disposed = false;

  bool get _canAsk => !_disposed && !_away && _available();

  /// Looks for pictures that are missing, and gets them.
  void look() {
    if (_disposed) return;
    _again = true;
    _failures = 0;
    _resting?.complete();
    _resting = null;
    if (_running) {
      _announce();
    } else {
      unawaited(_run());
    }
  }

  /// Like [look], once the chat has all that the host sent with the attach.
  void attached() {
    _attached = true;
    // A new link may be much slower. Ignore late timings from the old one.
    _link++;
    _window = _initialWindow;
    _roundTrip = null;
    look();
  }

  /// Gets the pictures of [page] for as long as the reader keeps them.
  void addPage(AcpTimeline page) {
    // The history can keep individual rows after the live timeline drops
    // them. Follow the pictures themselves, not the temporary page wrapper.
    // Even inline pictures can fill a saved placeholder.
    final pictures = acpTimelinePictures(page);
    if (pictures.isEmpty) return;
    _pagePictures
      ..removeWhere((picture) => picture.target == null)
      ..addAll(pictures.map(WeakReference.new));
    // The live rows can change while the chat is building.
    scheduleMicrotask(look);
  }

  /// Takes the pictures of [timeline], which the chat is about to replace, for
  /// those that come late in the new one.
  void keepPicturesOf(AcpTimeline timeline) => _held = [
    for (final image in acpTimelinePictures(timeline))
      if (image.data.isNotEmpty) image,
  ];

  /// Goes on where [previous] is, whose chat this one replaces.
  void continueFrom(AcpLatePictureLoader previous) {
    keepPicturesOf(previous._timeline());
    _pagePictures.addAll(previous._pagePictures);
  }

  /// Stops.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    AcpLatePicture.missed.removeListener(look);
    _engagement.removeListener(_onEngagement);
    _resting?.complete();
    _resting = null;
    _announce();
  }

  void _onEngagement() {
    final away = _engagement.value == UserEngagement.away;
    if (away == _away) return;
    _away = away;
    if (!away) look();
  }

  /// All pictures of the chat, those of the live timeline first.
  Iterable<AcpImageContent> get _pictures sync* {
    yield* acpTimelinePictures(_timeline());
    for (final reference in _pagePictures) {
      if (reference.target case final image?) yield image;
    }
  }

  /// The pictures to get, in order.
  Iterable<AcpLatePicture> get _wanted sync* {
    for (final image in _pictures) {
      if (image.latePicture case final picture?
          when picture.isMissing && picture.isShown) {
        yield picture;
      }
    }
  }

  /// Tells the pictures whether they come now.
  void _announce() {
    final coming = _running && _canAsk && _failures < _maxFailures
        ? _wanted.toSet()
        : <AcpLatePicture>{};
    for (final picture in _coming.difference(coming)) {
      picture.setComing(coming: false);
    }
    for (final picture in _coming = coming) {
      picture.setComing(coming: true);
    }
  }

  Future<void> _run() async {
    _running = true;
    var loaded = 0;
    try {
      while (_again && !_disposed) {
        _again = false;
        _announce();
        final held = _held;
        try {
          await _settled(forReuse: held.isNotEmpty);
        } on Object {
          // A new attach can arrive before the old replay reports failure.
          // Honor the pending request even when that replay never settled.
          if (_again) continue;
          rethrow;
        }
        if (_disposed) return;
        if (!identical(held, _held)) continue;
        loaded += await _reuse();
        if (_attached && identical(held, _held)) {
          _attached = false;
          _held = const [];
        }
        loaded += await _load();
        if (_disposed) return;
      }
    } on Object catch (error) {
      // The connection dropped before the words were here.
      _diagnostics.debug(
        'acp.pictures',
        'not_settled',
        fields: {'errorType': error.runtimeType},
      );
    } finally {
      _running = false;
      _announce();
    }
    if (_disposed || loaded == 0) return;
    _diagnostics.info(
      'acp.pictures',
      'loaded',
      fields: {'count': loaded, 'windowBytes': _window},
    );
    _onLoaded();
  }

  Future<void> _rest() async {
    if (!_canAsk || _failures >= _maxFailures) return;
    final resting = _resting = Completer<void>();
    final timer = Timer(retryDelay * (1 << (_failures - 1)), () {
      if (!resting.isCompleted) resting.complete();
    });
    await resting.future;
    timer.cancel();
    if (identical(_resting, resting)) _resting = null;
  }

  /// Takes pictures that this device has already, in another copy of the
  /// message.
  Future<int> _reuse() async {
    final missing = <int, Map<String, Set<AcpLatePicture>>>{};
    for (final image in _pictures) {
      final picture = image.latePicture;
      if (picture == null || !picture.isMissing) continue;
      final byHash = missing[picture.size] ??= {};
      (byHash[picture.hash] ??= {}).add(picture);
    }
    if (missing.isEmpty) return 0;
    var reused = 0;
    for (final image in [..._held, ..._pictures]) {
      final data = image.data;
      final byHash = missing[data.length];
      if (byHash == null) continue;
      final hash = await image.pictureHash();
      if (_disposed) break;
      final matches = byHash.remove(hash);
      if (matches == null) continue;
      for (final picture in matches) {
        if (!picture.isMissing) continue;
        picture.complete(data);
        reused++;
      }
      if (byHash.isEmpty) missing.remove(data.length);
      if (missing.isEmpty) break;
    }
    return reused;
  }

  /// Gets what is wanted, and returns how many pictures that were.
  ///
  /// Two pieces are on their way at any time, also where one picture ends and
  /// the next begins.
  Future<int> _load() async {
    final onTheWay = Queue<_Asked>();
    final asked = <AcpLatePicture, int>{};
    final checks = <Future<bool>>[];
    while (!_disposed) {
      _announce();
      while (_canAsk && _failures < _maxFailures && onTheWay.length < 2) {
        final next = _nextPiece(asked);
        if (next == null) break;
        final (:picture, :offset, :length) = next;
        asked[picture] = offset + length;
        onTheWay.add((
          picture: picture,
          offset: offset,
          answer: _ask(picture, offset, length),
        ));
      }
      if (onTheWay.isEmpty) {
        final here = await Future.wait(checks);
        return here.where((right) => right).length;
      }
      final (:picture, :offset, :answer) = onTheWay.removeFirst();
      final piece = await answer;
      if (piece == null) {
        // A later piece of this picture cannot be appended across the gap.
        // Drain it before retrying, keeping any other picture in the queue.
        asked.remove(picture);
        _failures++;
        await _rest();
        if (onTheWay.isNotEmpty && onTheWay.first.picture == picture) {
          await onTheWay.removeFirst().answer;
        }
        continue;
      }
      _failures = 0;
      if (!picture.isMissing) continue;
      if (picture.received != offset) {
        // The loader of the chat before this one was at it too.
        asked.remove(picture);
        continue;
      }
      if (piece.gone) {
        picture.markGone();
      } else if (picture.addPiece(piece.data)) {
        checks.add(_check(picture));
      }
    }
    return 0;
  }

  /// The next piece to ask for, after what was [asked] for already: of the
  /// first picture in order that is not under way as a whole.
  ({AcpLatePicture picture, int offset, int length})? _nextPiece(
    Map<AcpLatePicture, int> asked,
  ) {
    final hashes = <String>{};
    for (final picture in _wanted) {
      if (!hashes.add(picture.hash)) continue;
      // A loader that ended meanwhile did not come to check it.
      if (asked[picture] == null && picture.received >= picture.size) {
        picture.startOver();
      }
      final offset = asked[picture] ?? picture.received;
      if (offset >= picture.size) continue;
      final most = _roundTrip == null && asked.isEmpty
          ? _firstPiece
          : _window ~/ 2;
      final length = math.min(most, picture.size - offset);
      return (picture: picture, offset: offset, length: length);
    }
    return null;
  }

  /// Completes [picture], which is all here, wherever the chat shows it.
  Future<bool> _check(AcpLatePicture picture) async {
    final data = picture.join();
    final right = await compute(AcpImageContent.hashData, data) == picture.hash;
    if (!right) {
      // Another picture of this length must not take its place.
      _diagnostics.warning('acp.pictures', 'wrong_hash');
      picture.markGone();
      return false;
    }
    picture.complete(data);
    for (final image in _pictures) {
      final same = image.latePicture;
      if (same != null && same.isMissing && same.hash == picture.hash) {
        same.complete(data);
      }
    }
    return true;
  }

  /// Asks for [length] characters of [picture] from [offset] on. Returns `null`
  /// when they did not come.
  Future<_Piece?> _ask(AcpLatePicture picture, int offset, int length) async {
    final link = _link;
    final askedAt = _clock.elapsedMicroseconds;
    final underWay = _underWay += length;
    try {
      final body = await _request({
        'op': 'picture',
        'picture': {
          'hash': picture.hash,
          'size': picture.size,
          'at': ?picture.at,
          'offset': offset,
          'limit': length,
        },
      });
      if (link == _link) {
        _adapt(underWay, (_clock.elapsedMicroseconds - askedAt) / 1e6);
      }
      final piece = readAcpHistoryPicture(body);
      if (piece.gone || piece.data.length == length) return piece;
    } on Object catch (error) {
      _diagnostics.debug(
        'acp.pictures',
        'request_failed',
        fields: {'errorType': error.runtimeType},
      );
    } finally {
      _underWay -= length;
    }
    return null;
  }

  /// Sizes the window by the [seconds] that the last [length] characters asked
  /// for took to come.
  ///
  /// It does not go by the time between two pieces: after a packet was lost they
  /// come together, which looks like a fast link.
  void _adapt(int length, double seconds) {
    final roundTrip = _roundTrip = math.min(_roundTrip ?? seconds, seconds);
    // Too little to say how fast the link is.
    if (length < _window ~/ 2) return;
    final wait = (_roundTrips * roundTrip).clamp(_wait, _longestWait);
    _window = (length * wait / math.max(seconds, 0.001))
        .clamp(_window / 2, _window * 2)
        .clamp(_minWindow, _maxWindow)
        .round();
  }
}

typedef _Piece = ({String data, bool gone});

typedef _Asked = ({AcpLatePicture picture, int offset, Future<_Piece?> answer});
