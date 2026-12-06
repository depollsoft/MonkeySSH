/// Bounded client-side pagination cache for oversized ACP `session/list`
/// responses.
///
/// Agents sometimes return thousands of sessions in a single `session/list`
/// page. This cache slices oversized pages into at most [kAcpMaxListedSessions]
/// (256) entries per page, minting local continuation tokens that are resolved
/// strictly by map membership (never by prefix matching, since agent cursors
/// are opaque).
library;

import 'dart:collection';

import 'package:uuid/uuid.dart';

import '../models/acp_protocol.dart';

/// Maximum sessions returned in a single sliced page.
const int kAcpMaxListedSessions = 256;

/// Maximum buffered local continuation tails retained at once.
const int kAcpMaxSessionListContinuations = 16;

/// Lifetime of a buffered local continuation tail.
const Duration kAcpSessionListContinuationTtl = Duration(minutes: 10);

/// Prefix used for locally minted continuation tokens.
const String kAcpSessionListContinuationPrefix = 'monkeyssh-sessions-';

/// Raised when a locally cached continuation token expired or no longer
/// matches the requested `cwd`.
final class AcpSessionListExpiredException implements Exception {
  /// Creates an expired-list exception.
  const AcpSessionListExpiredException([
    this.message = 'The ACP session list expired. List sessions again.',
  ]);

  /// Safe, content-free error message.
  final String message;

  @override
  String toString() => message;
}

final class _CachedSessionPage {
  _CachedSessionPage({
    required this.cwd,
    required this.result,
    required this.expiresAt,
  });

  final String? cwd;
  AcpSessionListResult result;
  final DateTime expiresAt;
}

/// Callback that fetches one raw page from the agent's `session/list` RPC.
typedef AcpSessionListFetcher = Future<AcpSessionListResult> Function({
  String? cwd,
  String? cursor,
});

/// Slices oversized `session/list` pages into bounded chunks and serves
/// buffered continuations safely.
final class AcpSessionPageCache {
  /// Creates a page cache.
  AcpSessionPageCache({
    DateTime Function() clock = DateTime.now,
    String Function()? tokenFactory,
    this.maxListedSessions = kAcpMaxListedSessions,
    this.maxContinuations = kAcpMaxSessionListContinuations,
    this.ttl = kAcpSessionListContinuationTtl,
  }) : assert(maxListedSessions > 0),
       assert(maxContinuations > 0),
       _clock = clock,
       _tokenFactory = tokenFactory ?? const Uuid().v4;

  /// Maximum sessions returned per page.
  final int maxListedSessions;

  /// Maximum concurrent continuation buffers retained.
  final int maxContinuations;

  /// Continuation lifetime.
  final Duration ttl;

  final DateTime Function() _clock;
  final String Function() _tokenFactory;
  final LinkedHashMap<String, _CachedSessionPage> _continuations =
      LinkedHashMap<String, _CachedSessionPage>();

  /// Number of currently cached continuation tails.
  int get cachedContinuationCount => _continuations.length;

  /// Whether [cursor] is currently tracked as a local continuation token
  /// (strict map membership — never prefix-matched).
  bool containsCursor(String cursor) => _continuations.containsKey(cursor);

  /// Fetches one bounded page for [cwd] and [cursor].
  ///
  /// When [cursor] is a tracked local continuation key in this cache, validates
  /// `cwd` and expiration (throwing [AcpSessionListExpiredException] on
  /// mismatch/expiry) and serves the next slice without calling the agent.
  /// Any other cursor (including opaque agent cursors) is forwarded directly
  /// to [fetchFromAgent].
  Future<AcpSessionListResult> fetchPage({
    required String? cwd,
    required String? cursor,
    required AcpSessionListFetcher fetchFromAgent,
  }) async {
    if (cursor != null && _continuations.containsKey(cursor)) {
      final stored = _continuations.remove(cursor)!;
      if (stored.cwd != cwd || !stored.expiresAt.isAfter(_clock())) {
        throw const AcpSessionListExpiredException();
      }
      return _sliceAndStore(stored.result, cwd: cwd);
    }

    final result = await fetchFromAgent(cwd: cwd, cursor: cursor);
    return _sliceAndStore(result, cwd: cwd);
  }

  /// Removes [sessionId] from every cached continuation page (for example
  /// after `session/delete` or `session/archive`).
  void forgetSession(String sessionId) {
    if (sessionId.isEmpty || _continuations.isEmpty) return;
    for (final entry in _continuations.values) {
      final filtered = entry.result.sessions
          .where((session) => session.sessionId != sessionId)
          .toList(growable: false);
      if (filtered.length != entry.result.sessions.length) {
        entry.result = AcpSessionListResult(
          sessions: filtered,
          nextCursor: entry.result.nextCursor,
          meta: entry.result.meta,
          extensions: entry.result.extensions,
        );
      }
    }
  }

  /// Clears all cached continuations.
  void clear() => _continuations.clear();

  AcpSessionListResult _sliceAndStore(
    AcpSessionListResult listed, {
    required String? cwd,
  }) {
    _evictExpired();
    if (listed.sessions.length <= maxListedSessions) {
      return listed;
    }

    final pageSessions = listed.sessions.sublist(0, maxListedSessions);
    final remainingSessions = listed.sessions.sublist(maxListedSessions);
    final token = '$kAcpSessionListContinuationPrefix${_tokenFactory()}';

    while (_continuations.length >= maxContinuations) {
      _continuations.remove(_continuations.keys.first);
    }
    _continuations[token] = _CachedSessionPage(
      cwd: cwd,
      result: AcpSessionListResult(
        sessions: remainingSessions,
        nextCursor: listed.nextCursor,
        meta: listed.meta,
        extensions: listed.extensions,
      ),
      expiresAt: _clock().add(ttl),
    );

    final extensions = listed.extensions.containsKey('longNextCursor')
        ? Map<String, Object?>.unmodifiable(<String, Object?>{
            for (final MapEntry(:key, :value) in listed.extensions.entries)
              if (key != 'longNextCursor') key: value,
          })
        : listed.extensions;

    return AcpSessionListResult(
      sessions: pageSessions,
      nextCursor: token,
      meta: listed.meta,
      extensions: extensions,
    );
  }

  void _evictExpired() {
    final now = _clock();
    _continuations.removeWhere((_, entry) => !entry.expiresAt.isAfter(now));
  }
}
