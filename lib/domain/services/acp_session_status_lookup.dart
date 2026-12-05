import 'dart:async';
import 'dart:collection';

import 'package:flutter/foundation.dart';

import '../models/acp_protocol.dart';

/// Asks an agent whether it holds sessions open (unstable `session/status`),
/// for the rows a session list shows.
///
/// One lookup lives as long as one opening of a list: each id is asked at
/// most once and the answer is kept, so scrolling back never asks again.
/// At most [maxConcurrent] requests run at a time. Rows ask when they are
/// built and [release] their id when they are disposed, so ids still queued
/// when a row scrolls away are dropped. Nothing is asked on a timer.
///
/// [query] answers `null` when the agent cannot be asked or the request
/// failed; like an unknown status, that never reads as open.
class AcpSessionStatusLookup extends ChangeNotifier {
  /// Creates a lookup that asks through [query].
  AcpSessionStatusLookup(this._query, {this.maxConcurrent = 2})
    : assert(maxConcurrent > 0, 'maxConcurrent must be positive');

  final Future<AcpSessionStatus?> Function(String sessionId) _query;

  /// Most requests in flight at once.
  final int maxConcurrent;

  final Map<String, AcpSessionStatus?> _answers = <String, AcpSessionStatus?>{};
  final Map<String, int> _generations = <String, int>{};
  final Map<String, int> _inFlightGenerations = <String, int>{};
  final Set<String> _pendingReplacement = <String>{};
  final Queue<String> _queued = Queue<String>();
  final Set<String> _inFlight = <String>{};
  var _disposed = false;

  /// Whether the agent reported [sessionId] as open.
  bool isOpen(String sessionId) => _answers[sessionId] == AcpSessionStatus.open;

  /// Whether [sessionId] has been answered (open, saved, or unknown).
  bool isAnswered(String sessionId) => _answers.containsKey(sessionId);

  /// Asks for [sessionId] unless it is answered, queued, or in flight.
  ///
  /// Safe to call from `build`: it never notifies synchronously.
  void request(String sessionId) {
    if (_disposed || sessionId.isEmpty || _answers.containsKey(sessionId)) {
      return;
    }
    if (_inFlight.contains(sessionId)) {
      if (_inFlightGenerations[sessionId] != (_generations[sessionId] ?? 0)) {
        _pendingReplacement.add(sessionId);
      }
      return;
    }
    if (_queued.contains(sessionId)) {
      return;
    }
    _queued.add(sessionId);
    _pump();
  }

  /// Drops [sessionId] from the queue if its request has not started.
  void release(String sessionId) {
    _queued.remove(sessionId);
    _pendingReplacement.remove(sessionId);
  }

  /// Clears any cached, queued, or in-flight status for [sessionId] so
  /// subsequent builds do not display stale open state (for example after
  /// archiving a session).
  void invalidate(String sessionId) {
    if (sessionId.isEmpty) return;
    _generations[sessionId] = (_generations[sessionId] ?? 0) + 1;
    final hadOpen = _answers[sessionId] == AcpSessionStatus.open;
    _answers.remove(sessionId);
    _queued.remove(sessionId);
    _pendingReplacement.remove(sessionId);
    if (hadOpen && !_disposed) notifyListeners();
  }

  void _pump() {
    while (!_disposed &&
        _inFlight.length < maxConcurrent &&
        _queued.isNotEmpty) {
      final sessionId = _queued.removeFirst();
      final generation = _generations[sessionId] ?? 0;
      _inFlight.add(sessionId);
      _inFlightGenerations[sessionId] = generation;
      unawaited(_ask(sessionId, generation));
    }
  }

  Future<void> _ask(String sessionId, int generation) async {
    AcpSessionStatus? status;
    var completed = false;
    try {
      // Yield first, so a request made during build starts after it.
      await Future<void>.value();
      if (_disposed || (_generations[sessionId] ?? 0) != generation) return;
      status = await _query(sessionId);
      completed = true;
    } on Object {
      status = null;
      completed = true;
    } finally {
      _inFlight.remove(sessionId);
      _inFlightGenerations.remove(sessionId);
      if (completed &&
          !_disposed &&
          (_generations[sessionId] ?? 0) == generation) {
        _answers[sessionId] = status;
        if (status == AcpSessionStatus.open) notifyListeners();
      } else if (!_disposed &&
          _pendingReplacement.remove(sessionId) &&
          !_answers.containsKey(sessionId) &&
          !_queued.contains(sessionId)) {
        _queued.add(sessionId);
      }
      if (!_disposed) _pump();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _queued.clear();
    _pendingReplacement.clear();
    super.dispose();
  }
}
