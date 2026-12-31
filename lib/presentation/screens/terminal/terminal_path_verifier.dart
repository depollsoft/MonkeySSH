import 'dart:async';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';

import '../../../domain/services/diagnostics_log_service.dart';
import '../../../domain/services/remote_file_service.dart';
import '../../../domain/services/ssh_service.dart';
import 'terminal_screen_policy.dart';

/// Holds every path a large screen can show at once, and their directories. If
/// it held fewer, each refresh would check the paths the last one pushed out.
const _maxVerifiedTerminalPathCacheEntries = 1024;
const _maxPendingTerminalPathVerifications = 128;
const _terminalPathVerificationTimeout = Duration(seconds: 5);

/// Longest wait for one reply while the server still answers other requests.
/// Leaves a server that needs a second for each check time for sixteen.
const _terminalPathVerificationLongestWait = Duration(seconds: 20);
const _terminalPathVerificationChannelBackoff = Duration(seconds: 10);
const _terminalPathVerificationBatchDelay = Duration(milliseconds: 50);

/// How long a missing path stays missing. Agents name a file before they write
/// it, so a background check looks again after this.
const _missingTerminalPathLifetime = Duration(seconds: 30);

/// Paths checked at once. SFTP matches replies to requests by id, so a list of
/// paths costs a few round trips instead of one for each path. The server still
/// answers one `stat` after the other, so this only fills the wait between them.
const _maxConcurrentTerminalPathVerifications = 16;

/// Replies to checks sent together land close together and share one refresh.
const _terminalPathVerificationGatherDelay = Duration(milliseconds: 16);

/// Shortest time between two refreshes, whatever batches the results are from.
const _terminalPathVerificationNotifyInterval = Duration(milliseconds: 100);

typedef _VerifiedTerminalPath = ({
  String terminalPath,
  String resolvedPath,
  bool exists,
  DateTime checkedAt,
});

/// Verifies terminal paths with bounded caches, one bounded batch at a time and
/// backoff.
class TerminalPathVerifier {
  /// Callbacks supply the owning connection's current scope and lifecycle.
  TerminalPathVerifier({
    required this.currentScope,
    required this.workingDirectory,
    required SshSession? Function() activeSession,
    required bool Function() isMounted,
    required this.onCacheChanged,
    required void Function(String) showMessage,
    this.now = DateTime.now,
  }) : _activeSession = activeSession,
       _isMounted = isMounted,
       _showTerminalLinkMessage = showMessage;

  /// Reads the current host, connection and directory cache scope.
  final String Function() currentScope;

  /// Reads the current remote working directory.
  final String? Function() workingDirectory;
  final SshSession? Function() _activeSession;
  final bool Function() _isMounted;

  /// Refreshes path decoration as a background batch updates the cache.
  final void Function() onCacheChanged;
  final void Function(String) _showTerminalLinkMessage;

  /// Clock used to expire transport backoff.
  final DateTime Function() now;

  /// Whether the owning screen still accepts verification results.
  bool get mounted => _isMounted();

  /// Session that owns the cached SFTP transport.
  SshSession? get verificationSession => _terminalPathVerificationSession;

  /// Cancels the scheduled batch when the owner is disposed.
  void cancelPendingBatch() {
    _terminalPathVerificationBatchTimer?.cancel();
    _terminalPathVerificationNotifyTimer?.cancel();
    _terminalPathVerificationNotifyTimer = null;
    _unshownResultsAreCurrent = null;
  }

  final Map<String, _VerifiedTerminalPath> _verifiedTerminalPathCache =
      <String, _VerifiedTerminalPath>{};

  /// `stat` results keyed by resolved remote path, so paths sharing a
  /// directory prefix probe it once and a shrunken link is a hit on tap.
  final Map<String, ({bool exists, DateTime checkedAt})> _resolvedPathExists =
      {};

  /// Memo of the pure ambiguity analysis behind
  /// [shouldActivateTerminalFilePath]; it runs per path per row refresh while
  /// verification is pending.
  final Map<String, bool> _optimisticTerminalFilePaths = <String, bool>{};

  /// Paths the running batch is checking, or could not check, so that a refresh
  /// halfway through the batch does not queue them again.
  final Set<String> _activeTerminalPathVerificationKeys = {};

  /// `stat` requests without a reply yet, keyed by resolved remote path.
  final Map<String, Future<SftpFileAttrs>> _pendingStats = {};
  Future<String>? _pendingHomeDirectory;

  /// Restarts the timeout of every waiting request when a reply arrives, which
  /// tells a slow server from a silent one.
  final Set<void Function()> _restartReplyTimeouts = {};

  /// Starts more checks for newly queued paths while a batch runs.
  void Function()? _extendTerminalPathVerificationBatch;

  /// Runs while a refresh waits for more results, and then until the next
  /// refresh is allowed.
  Timer? _terminalPathVerificationNotifyTimer;

  /// Set while results wait for a refresh: whether they still belong to the
  /// directory and connection on screen.
  bool Function()? _unshownResultsAreCurrent;

  String? _terminalPathCacheScope;
  SshSession? _terminalPathVerificationSession;
  Future<SftpClient?>? _terminalPathVerificationSftpFuture;
  SftpClient? _terminalPathVerificationSftp;

  /// Whether others had given up the client that the last batch failed on.
  bool _othersGaveUpSftp = false;
  String? _terminalPathVerificationHomeDirectory;
  DateTime? _terminalPathVerificationBackoffUntil;
  final Map<String, String> _pendingTerminalPathVerifications = {};
  bool _isTerminalPathVerificationBatchScheduled = false;
  Timer? _terminalPathVerificationBatchTimer;
  String _terminalPathCacheKey(String terminalPath) =>
      '${_currentTerminalPathCacheScope()}:$terminalPath';

  String _currentTerminalPathCacheScope() => currentScope();

  /// Drops cached and queued paths when the directory or connection changes.
  void syncVerifiedTerminalPathCacheScope() {
    final nextScope = _currentTerminalPathCacheScope();
    if (_terminalPathCacheScope == nextScope) {
      return;
    }
    _terminalPathCacheScope = nextScope;
    resetVerifiedTerminalPathCache();
  }

  /// Clears both positive and negative verification results and queued paths.
  void resetVerifiedTerminalPathCache() {
    _verifiedTerminalPathCache.clear();
    _resolvedPathExists.clear();
    _activeTerminalPathVerificationKeys.clear();
    _pendingTerminalPathVerifications.clear();
    _unshownResultsAreCurrent = null;
  }

  void _cacheVerifiedTerminalPath(
    String cacheKey, {
    required String terminalPath,
    required String resolvedPath,
  }) => _storeVerifiedTerminalPath(cacheKey, (
    terminalPath: terminalPath,
    resolvedPath: resolvedPath,
    exists: true,
    checkedAt: now(),
  ));

  /// Remembers that no substring of the path at [cacheKey] exists remotely, so
  /// the link is dropped and the dead path is not probed again on every repaint.
  void _cacheNonexistentTerminalPath(
    String cacheKey, {
    required String terminalPath,
  }) => _storeVerifiedTerminalPath(cacheKey, (
    terminalPath: terminalPath,
    resolvedPath: '',
    exists: false,
    checkedAt: now(),
  ));

  bool _isMissingResultExpired(DateTime checkedAt) =>
      now().difference(checkedAt) >= _missingTerminalPathLifetime;

  /// The cached result for [terminalPath], or null when it has to be checked.
  ///
  /// A result that found only part of the path, or nothing, expires. With
  /// [recheckMissing] it never counts.
  _VerifiedTerminalPath? _currentVerifiedTerminalPath(
    String cacheKey,
    String terminalPath, {
    required bool recheckMissing,
  }) {
    final cached = _verifiedTerminalPathCache[cacheKey];
    if (cached == null ||
        cached.exists && cached.terminalPath == terminalPath) {
      return cached;
    }
    return recheckMissing || _isMissingResultExpired(cached.checkedAt)
        ? null
        : cached;
  }

  void _storeVerifiedTerminalPath(
    String cacheKey,
    _VerifiedTerminalPath verifiedPath,
  ) {
    _verifiedTerminalPathCache.remove(cacheKey);
    _verifiedTerminalPathCache[cacheKey] = verifiedPath;
    while (_verifiedTerminalPathCache.length >
        _maxVerifiedTerminalPathCacheEntries) {
      _verifiedTerminalPathCache.remove(_verifiedTerminalPathCache.keys.first);
    }
  }

  /// Forgets the transport, home directory, backoff and pending paths.
  void disposeTerminalPathVerificationSftp() {
    _resolvedPathExists.clear();
    _terminalPathVerificationSftp = null;
    _terminalPathVerificationSftpFuture = null;
    _terminalPathVerificationSession = null;
    _terminalPathVerificationHomeDirectory = null;
    _terminalPathVerificationBackoffUntil = null;
    _pendingTerminalPathVerifications.clear();
    _activeTerminalPathVerificationKeys.clear();
    _forgetPendingRequests();
  }

  void _forgetPendingRequests() {
    _pendingStats.clear();
    _pendingHomeDirectory = null;
  }

  Future<SftpClient> _openTerminalPathVerificationSftp(
    SshSession session,
  ) async {
    final sftpOpenFuture = session.sftp();
    try {
      return await sftpOpenFuture.timeout(_terminalPathVerificationTimeout);
    } on TimeoutException {
      session.discardSftpOpen(sftpOpenFuture);
      rethrow;
    }
  }

  Future<SftpClient?> _resolveTerminalPathVerificationSftp(
    SshSession session, {
    required bool allowBackoff,
  }) async {
    if (!identical(_terminalPathVerificationSession, session)) {
      if (_terminalPathVerificationSession != null) {
        disposeTerminalPathVerificationSftp();
      }
      _terminalPathVerificationSession = session;
    }

    final cachedSftp = _terminalPathVerificationSftp;
    if (cachedSftp != null) {
      if (!cachedSftp.isGivenUp) return cachedSftp;
      _forgetSftp();
    }

    final inFlight = _terminalPathVerificationSftpFuture;
    if (inFlight != null) {
      return inFlight;
    }

    if (allowBackoff && _isTerminalPathVerificationBackedOff()) {
      DiagnosticsLogService.instance.debug(
        'terminal',
        'sftp_path_resolution_deferred',
        fields: {'connectionId': session.connectionId},
      );
      return null;
    }

    final future = _openTerminalPathVerificationSftp(session)
        .then<SftpClient?>((sftp) {
          if (!identical(_terminalPathVerificationSession, session)) {
            return null;
          }
          _terminalPathVerificationBackoffUntil = null;
          _terminalPathVerificationSftp = sftp;
          return sftp;
        });
    _terminalPathVerificationSftpFuture = future;
    try {
      return await future;
    } on Object catch (error) {
      _recordTerminalPathVerificationBackoff(session, error);
      rethrow;
    } finally {
      if (identical(_terminalPathVerificationSftpFuture, future)) {
        _terminalPathVerificationSftpFuture = null;
      }
    }
  }

  bool _isTerminalPathVerificationBackedOff() =>
      _terminalPathVerificationBackoffRemaining() != null;

  Duration? _terminalPathVerificationBackoffRemaining() {
    final backoffUntil = _terminalPathVerificationBackoffUntil;
    if (backoffUntil == null) {
      return null;
    }
    final remaining = backoffUntil.difference(now());
    if (remaining > Duration.zero) {
      return remaining;
    }
    _terminalPathVerificationBackoffUntil = null;
    return null;
  }

  void _recordTerminalPathVerificationBackoff(
    SshSession session,
    Object error,
  ) {
    if (!_isRecoverableTerminalPathVerificationSftpError(error)) {
      return;
    }
    _terminalPathVerificationBackoffUntil = now().add(
      _terminalPathVerificationChannelBackoff,
    );
    DiagnosticsLogService.instance.debug(
      'terminal',
      'sftp_path_resolution_backoff',
      fields: {
        'connectionId': session.connectionId,
        'delayMs': _terminalPathVerificationChannelBackoff.inMilliseconds,
        'errorType': error.runtimeType.toString(),
      },
    );
  }

  bool _isRecoverableTerminalPathVerificationSftpError(Object error) =>
      error is TimeoutException ||
      error is SSHError ||
      error is SftpError && error is! SftpStatusError;

  void _handleTerminalPathVerificationSftpFailure(
    SftpClient sftp,
    Object error,
  ) {
    if (!_isRecoverableTerminalPathVerificationSftpError(error)) {
      return;
    }
    final session = _terminalPathVerificationSession;
    if (session != null) {
      _recordTerminalPathVerificationBackoff(session, error);
    }
    if (!identical(_terminalPathVerificationSftp, sftp)) {
      return;
    }
    DiagnosticsLogService.instance.debug(
      'terminal',
      'sftp_path_resolution_client_discarded',
      fields: {
        if (session != null) 'connectionId': session.connectionId,
        'errorType': error.runtimeType.toString(),
      },
    );
    _othersGaveUpSftp = sftp.isGivenUp;
    session?.discardSftpClient(sftp, timedOut: error is TimeoutException);
    _forgetSftp();
  }

  void _forgetSftp() {
    _forgetPendingRequests();
    _terminalPathVerificationSftp = null;
    _terminalPathVerificationHomeDirectory = null;
  }

  /// Sends a request that is dropped once no check waits for it any more.
  Future<T> _ask<T>(SftpClient sftp, Future<T> Function() request) {
    final reply = SftpClient.withRequestTimeout(
      _terminalPathVerificationLongestWait,
      request,
    );
    reply
        .then<void>(
          (_) => _recordReply(sftp),
          onError: (Object error) {
            if (error is! TimeoutException) _recordReply(sftp);
          },
        )
        .ignore();
    return reply;
  }

  Future<String?> _resolveTerminalPathVerificationHomeDirectory(
    SftpClient sftp,
    String terminalPath,
    String scope,
  ) async {
    if (terminalPath != '~' && !terminalPath.startsWith('~/')) {
      return null;
    }
    final cachedHomeDirectory = _terminalPathVerificationHomeDirectory;
    if (cachedHomeDirectory != null) {
      return cachedHomeDirectory;
    }

    final homeDirectory = normalizeSftpAbsolutePath(
      await _resolveTerminalPathVerificationSftpOperation(
        sftp,
        () => _requestHomeDirectory(sftp),
        scope: scope,
      ),
    );
    if (!mounted ||
        scope != _currentTerminalPathCacheScope() ||
        !identical(sftp, _terminalPathVerificationSftp) ||
        !identical(_activeSession(), _terminalPathVerificationSession)) {
      return null;
    }
    _terminalPathVerificationHomeDirectory = homeDirectory;
    return homeDirectory;
  }

  /// Checks that need the same `stat` at the same time share one request.
  Future<SftpFileAttrs> _requestStat(SftpClient sftp, String resolvedPath) {
    final pending = _pendingStats[resolvedPath];
    if (pending != null) return pending;
    final request = _ask(sftp, () => sftp.stat(resolvedPath));
    _pendingStats[resolvedPath] = request;
    request.whenComplete(() {
      if (identical(_pendingStats[resolvedPath], request)) {
        _pendingStats.remove(resolvedPath);
      }
    }).ignore();
    return request;
  }

  Future<String> _requestHomeDirectory(SftpClient sftp) {
    final pending = _pendingHomeDirectory;
    if (pending != null) return pending;
    final request = _ask(sftp, () => sftp.absolute('.'));
    _pendingHomeDirectory = request;
    request.whenComplete(() {
      if (identical(_pendingHomeDirectory, request)) {
        _pendingHomeDirectory = null;
      }
    }).ignore();
    return request;
  }

  void _recordReply(SftpClient sftp) {
    // Requests of a discarded client fail late and say nothing about this one.
    if (identical(sftp, _terminalPathVerificationSftp)) {
      for (final restart in _restartReplyTimeouts) {
        restart();
      }
    }
  }

  /// Waits for [request] until the server has sent no reply at all for the
  /// timeout. A server that answers one request after the other reaches the
  /// last of several only after the rest, which is not a failure. One that
  /// never answers [request] but keeps answering others is given up on later.
  Future<T> _awaitTerminalPathVerificationReply<T>(Future<T> request) async {
    final silence = Completer<T>();
    void giveUp() {
      if (!silence.isCompleted) {
        silence.completeError(TimeoutException('No SFTP reply'));
      }
    }

    final limit = Timer(_terminalPathVerificationLongestWait, giveUp);
    Timer? timeout;
    void restart() {
      timeout?.cancel();
      timeout = Timer(_terminalPathVerificationTimeout, giveUp);
    }

    restart();
    _restartReplyTimeouts.add(restart);
    try {
      return await Future.any([request, silence.future]);
    } finally {
      _restartReplyTimeouts.remove(restart);
      timeout?.cancel();
      limit.cancel();
    }
  }

  Future<T> _resolveTerminalPathVerificationSftpOperation<T>(
    SftpClient sftp,
    Future<T> Function() operation, {
    required String scope,
  }) async {
    try {
      return await _awaitTerminalPathVerificationReply(operation());
    } on Object catch (error) {
      if (mounted &&
          scope == _currentTerminalPathCacheScope() &&
          identical(_activeSession(), _terminalPathVerificationSession) &&
          identical(sftp, _terminalPathVerificationSftp)) {
        _handleTerminalPathVerificationSftpFailure(sftp, error);
      }
      rethrow;
    }
  }

  _VerifiedTerminalPath? _verifiedTerminalPath(String terminalPath) {
    syncVerifiedTerminalPathCacheScope();
    return _verifiedTerminalPathCache[_terminalPathCacheKey(terminalPath)];
  }

  /// Returns the verified substring, or an optimistic explicit path.
  String? interactiveTerminalFilePathCandidate(String terminalPath) {
    final verifiedPath = _verifiedTerminalPath(terminalPath);
    if (verifiedPath != null) {
      // Verification has resolved: link the longest existing substring, or
      // nothing if no substring of the path exists remotely.
      return verifiedPath.exists ? verifiedPath.terminalPath : null;
    }
    // Verification is still pending: optimistically link explicit paths so the
    // link appears immediately, then it shrinks (or drops) once `stat` lands.
    return _isOptimisticTerminalFilePath(terminalPath) ? terminalPath : null;
  }

  /// A direct tap can retry a cached miss without making it an active link.
  bool wasMissing(String terminalPath) =>
      _verifiedTerminalPath(terminalPath)?.exists == false;

  /// Whether this path currently has an optimistic or verified link target.
  bool isInteractiveTerminalFilePath(String terminalPath) {
    final verifiedPath = _verifiedTerminalPath(terminalPath);
    if (verifiedPath != null) {
      return verifiedPath.exists;
    }
    return _isOptimisticTerminalFilePath(terminalPath);
  }

  /// Whether a not-yet-verified path should behave like a link in the meantime.
  bool _isOptimisticTerminalFilePath(String terminalPath) {
    final cached = _optimisticTerminalFilePaths[terminalPath];
    if (cached != null) {
      return cached;
    }
    final optimistic = shouldActivateTerminalFilePath(
      terminalPath,
      hasVerifiedPath: false,
    );
    _storeBounded(_optimisticTerminalFilePaths, terminalPath, optimistic);
    return optimistic;
  }

  static void _storeBounded<T>(Map<String, T> cache, String key, T value) {
    cache[key] = value;
    while (cache.length > _maxVerifiedTerminalPathCacheEntries) {
      cache.remove(cache.keys.first);
    }
  }

  /// Queues a supported path once, retaining at most 128 pending candidates.
  void primeTerminalFilePathVerification(String terminalPath) {
    if (!isSupportedTerminalFilePath(terminalPath)) {
      return;
    }

    syncVerifiedTerminalPathCacheScope();
    final cacheKey = _terminalPathCacheKey(terminalPath);
    if (_currentVerifiedTerminalPath(
              cacheKey,
              terminalPath,
              recheckMissing: false,
            ) !=
            null ||
        _activeTerminalPathVerificationKeys.contains(cacheKey) ||
        _pendingTerminalPathVerifications.containsKey(cacheKey)) {
      return;
    }

    _enqueueTerminalPathVerification(cacheKey, terminalPath);
    _extendTerminalPathVerificationBatch?.call();
    _scheduleTerminalPathVerificationBatch();
  }

  void _enqueueTerminalPathVerification(String cacheKey, String terminalPath) {
    _pendingTerminalPathVerifications[cacheKey] = terminalPath;
    while (_pendingTerminalPathVerifications.length >
        _maxPendingTerminalPathVerifications) {
      _pendingTerminalPathVerifications.remove(
        _pendingTerminalPathVerifications.keys.first,
      );
    }
  }

  void _scheduleTerminalPathVerificationBatch([
    Duration delay = _terminalPathVerificationBatchDelay,
  ]) {
    if (_isTerminalPathVerificationBatchScheduled) {
      return;
    }
    _isTerminalPathVerificationBatchScheduled = true;
    // Use a cancelable timer (not Future.delayed) so the pending batch is torn
    // down in dispose() rather than lingering until it fires.
    _terminalPathVerificationBatchTimer = Timer(delay, () async {
      _terminalPathVerificationBatchTimer = null;
      Duration? nextDelay;
      try {
        if (!mounted) {
          _pendingTerminalPathVerifications.clear();
          _activeTerminalPathVerificationKeys.clear();
          return;
        }
        nextDelay = await _verifyPendingTerminalFilePaths();
      } finally {
        _isTerminalPathVerificationBatchScheduled = false;
        if (mounted && _pendingTerminalPathVerifications.isNotEmpty) {
          _scheduleTerminalPathVerificationBatch(
            nextDelay ?? _terminalPathVerificationBatchDelay,
          );
        }
      }
    });
  }

  Future<Duration?> _verifyPendingTerminalFilePaths() async {
    syncVerifiedTerminalPathCacheScope();
    if (_pendingTerminalPathVerifications.isEmpty) {
      return null;
    }

    final backoffRemaining = _terminalPathVerificationBackoffRemaining();
    if (backoffRemaining != null) {
      DiagnosticsLogService.instance.debug(
        'terminal',
        'sftp_path_resolution_batch_deferred',
        fields: {'pendingCount': _pendingTerminalPathVerifications.length},
      );
      return backoffRemaining;
    }

    final session = _activeSession();
    if (session == null) {
      _pendingTerminalPathVerifications.clear();
      _activeTerminalPathVerificationKeys.clear();
      return null;
    }

    final scope = _currentTerminalPathCacheScope();
    final workingDirectory = this.workingDirectory();
    bool ownsScope() =>
        mounted &&
        scope == _currentTerminalPathCacheScope() &&
        identical(session, _activeSession());
    _othersGaveUpSftp = false;
    SftpClient? used;
    try {
      final sftp = used = await _resolveTerminalPathVerificationSftp(
        session,
        allowBackoff: true,
      );
      if (sftp == null || !ownsScope()) {
        return null;
      }

      final batch = Completer<void>();
      // Paths queued after the client was dropped wait for the next batch,
      // which opens a new one.
      bool canCheckMore() =>
          !batch.isCompleted &&
          identical(sftp, _terminalPathVerificationSftp) &&
          !sftp.isGivenUp &&
          _pendingTerminalPathVerifications.isNotEmpty;
      Future<void> verifyPaths() async {
        while (canCheckMore()) {
          if (!ownsScope()) return;
          final entry = _pendingTerminalPathVerifications.entries.first;
          _pendingTerminalPathVerifications.remove(entry.key);
          if (_currentVerifiedTerminalPath(
                entry.key,
                entry.value,
                recheckMissing: false,
              ) !=
              null) {
            continue;
          }
          final previous = _verifiedTerminalPathCache[entry.key];
          _activeTerminalPathVerificationKeys.add(entry.key);
          try {
            await _resolveVerifiedTerminalFilePathWithSftp(
              sftp,
              entry.value,
              showErrors: false,
              recheckMissing: false,
              scope: scope,
              workingDirectory: workingDirectory,
            );
            // This result may have arrived together with the failure that ended
            // the batch, and then it still has to be shown.
            if (!ownsScope() ||
                !_verifiedTerminalPathCache.containsKey(entry.key)) {
              return;
            }
            if (!batch.isCompleted) {
              _activeTerminalPathVerificationKeys.remove(entry.key);
            }
            // An expired miss can be confirmed without changing any link.
            if (_verifiedTerminalPathCache[entry.key]?.resolvedPath !=
                previous?.resolvedPath) {
              _showResults(ownsScope);
            }
          } on TimeoutException {
            rethrow;
          } on SftpStatusError {
            // Background path verification is opportunistic.
          } on SSHError {
            rethrow;
          } on SftpError {
            rethrow;
          } on Object catch (error, stackTrace) {
            DiagnosticsLogService.instance.warning(
              'terminal',
              'sftp_path_resolution_failed',
              fields: {'errorType': error.runtimeType.toString()},
            );
            if (kDebugMode) {
              debugPrint('Failed to resolve terminal file path: $error');
              debugPrint('$stackTrace');
            }
          }
        }
      }

      var running = 0;
      void startChecks() {
        while (canCheckMore() &&
            running < _maxConcurrentTerminalPathVerifications) {
          running++;
          verifyPaths().then(
            (_) {
              running--;
              if (running == 0 && !batch.isCompleted) batch.complete();
            },
            // The first failure ends the batch without waiting for requests
            // that the same broken client may never answer.
            onError: (Object error, StackTrace stackTrace) {
              running--;
              if (!batch.isCompleted) batch.completeError(error, stackTrace);
            },
          );
        }
      }

      startChecks();
      if (running > 0) {
        _extendTerminalPathVerificationBatch = startChecks;
        await batch.future;
      }
    } on Object catch (error, stackTrace) {
      if (!ownsScope()) return null;
      // Background verification is opportunistic. Abandon this batch on a
      // client failure instead of retrying it indefinitely while output is
      // idle. New output, or the refresh that shows results of this batch, can
      // enqueue these paths again, respecting channel backoff. A retry without
      // a new result causes no refresh, so it is the last one. Failures must
      // not be cached as nonexistent paths. The batch sent nothing more once
      // others had given the client up, so the rest gets its one try later. A
      // tap can have opened the next client since.
      final current = _terminalPathVerificationSftp;
      final hasNextSftp = current != null && !identical(current, used);
      if (!_othersGaveUpSftp && !hasNextSftp) {
        _pendingTerminalPathVerifications.clear();
      }
      if (_isTerminalPathVerificationBackedOff()) {
        return null;
      }
      DiagnosticsLogService.instance.warning(
        'terminal',
        'sftp_path_resolution_failed',
        fields: {'errorType': error.runtimeType.toString()},
      );
      if (kDebugMode) {
        debugPrint('Failed to resolve terminal file paths: $error');
        debugPrint('$stackTrace');
      }
    } finally {
      _extendTerminalPathVerificationBatch = null;
      _activeTerminalPathVerificationKeys.clear();
    }
    return null;
  }

  /// Refreshes the screen for a new result, together with others that land soon
  /// after it. Outlives the batch, so short batches share the same limit and a
  /// failed one still shows what it found.
  void _showResults(bool Function() areCurrent) {
    _unshownResultsAreCurrent = areCurrent;
    _terminalPathVerificationNotifyTimer ??= Timer(
      _terminalPathVerificationGatherDelay,
      _refreshForUnshownResults,
    );
  }

  void _refreshForUnshownResults() {
    _terminalPathVerificationNotifyTimer = null;
    final areCurrent = _unshownResultsAreCurrent;
    _unshownResultsAreCurrent = null;
    if (areCurrent == null || !areCurrent()) return;
    onCacheChanged();
    _terminalPathVerificationNotifyTimer = Timer(
      _terminalPathVerificationNotifyInterval,
      _refreshForUnshownResults,
    );
  }

  Future<String?> _resolveVerifiedTerminalFilePathWithSftp(
    SftpClient sftp,
    String terminalPath, {
    required bool showErrors,
    required bool recheckMissing,
    required String scope,
    required String? workingDirectory,
    bool exact = false,
  }) async {
    bool ownsScope() =>
        mounted &&
        scope == _currentTerminalPathCacheScope() &&
        identical(sftp, _terminalPathVerificationSftp) &&
        identical(_activeSession(), _terminalPathVerificationSession);
    if (!ownsScope()) return null;
    // Explicit hyperlinks must not reuse a heuristic match to another file or
    // a parent directory. Keep their results separate from detected text.
    final cacheKey = exact
        ? '$scope:exact:$terminalPath'
        : '$scope:$terminalPath';
    final cachedPath = _currentVerifiedTerminalPath(
      cacheKey,
      terminalPath,
      recheckMissing: recheckMissing,
    );
    if (cachedPath != null) {
      return cachedPath.exists ? cachedPath.resolvedPath : null;
    }

    final isExplicitPath = isExplicitTerminalFilePath(terminalPath);
    // Probe from the full path down through its directory prefixes so the
    // longest substring that actually exists wins (candidates are ordered
    // longest first).
    final verificationCandidates = exact
        ? [terminalPath]
        : resolveTerminalFilePathExistenceCandidates(terminalPath);
    for (final candidate in verificationCandidates) {
      final homeDirectory = await _resolveTerminalPathVerificationHomeDirectory(
        sftp,
        candidate,
        scope,
      );
      if (!ownsScope()) return null;
      final resolvedPath = resolveRequestedSftpPath(
        candidate,
        workingDirectory: workingDirectory,
        homeDirectory: homeDirectory,
      );
      if (resolvedPath == null) {
        continue;
      }

      final known = _resolvedPathExists[resolvedPath];
      if (known?.exists != true) {
        if (known != null &&
            !recheckMissing &&
            !_isMissingResultExpired(known.checkedAt)) {
          continue;
        }
        try {
          await _resolveTerminalPathVerificationSftpOperation(
            sftp,
            () => _requestStat(sftp, resolvedPath),
            scope: scope,
          );
        } on SftpStatusError catch (error) {
          if (!ownsScope()) return null;
          if (error.code == SftpStatusCode.noSuchFile) {
            _storeBounded(_resolvedPathExists, resolvedPath, (
              exists: false,
              checkedAt: now(),
            ));
            continue;
          }
          rethrow;
        }
        if (!ownsScope()) return null;
        _storeBounded(_resolvedPathExists, resolvedPath, (
          exists: true,
          checkedAt: now(),
        ));
      }

      _cacheVerifiedTerminalPath(
        cacheKey,
        terminalPath: candidate,
        resolvedPath: resolvedPath,
      );
      if (candidate != terminalPath) {
        _cacheVerifiedTerminalPath(
          '$scope:$candidate',
          terminalPath: candidate,
          resolvedPath: resolvedPath,
        );
      }
      return resolvedPath;
    }

    if (!ownsScope()) return null;
    _cacheNonexistentTerminalPath(cacheKey, terminalPath: terminalPath);
    if (showErrors && isExplicitPath) {
      _showTerminalLinkMessage(
        'Could not open "$terminalPath" in SFTP: path does not exist',
      );
    }
    return null;
  }

  /// Resolves a tapped path immediately, bypassing background channel backoff.
  /// A path that was missing before is looked up again.
  ///
  /// [exact] preserves explicit hyperlink destinations without trying alternate
  /// parses or parent directories. The caller reports failures in that mode.
  Future<String?> resolveVerifiedTerminalFilePath(
    String terminalPath, {
    bool exact = false,
  }) async {
    syncVerifiedTerminalPathCacheScope();
    final cacheKey = exact
        ? '${_currentTerminalPathCacheScope()}:exact:$terminalPath'
        : _terminalPathCacheKey(terminalPath);
    final cachedPath = _currentVerifiedTerminalPath(
      cacheKey,
      terminalPath,
      recheckMissing: true,
    );
    if (cachedPath != null) {
      return cachedPath.exists ? cachedPath.resolvedPath : null;
    }

    final scope = _currentTerminalPathCacheScope();
    final workingDirectory = this.workingDirectory();
    final session = _activeSession();
    final isExplicitPath = !exact && isExplicitTerminalFilePath(terminalPath);
    if (session == null) {
      if (isExplicitPath) {
        _showTerminalLinkMessage('Could not open "$terminalPath" in SFTP');
      }
      return null;
    }

    try {
      final sftp = await _resolveTerminalPathVerificationSftp(
        session,
        allowBackoff: false,
      );
      if (sftp == null) {
        return null;
      }
      return await _resolveVerifiedTerminalFilePathWithSftp(
        sftp,
        terminalPath,
        showErrors: !exact,
        recheckMissing: true,
        scope: scope,
        workingDirectory: workingDirectory,
        exact: exact,
      );
    } on TimeoutException {
      if (!mounted ||
          scope != _currentTerminalPathCacheScope() ||
          !identical(session, _activeSession())) {
        return null;
      }
      if (isExplicitPath) {
        _showTerminalLinkMessage('Timed out opening "$terminalPath" in SFTP');
      }
      return null;
    } on SftpStatusError catch (error) {
      if (!mounted ||
          scope != _currentTerminalPathCacheScope() ||
          !identical(session, _activeSession())) {
        return null;
      }
      if (isExplicitPath) {
        final message = error.code == SftpStatusCode.noSuchFile
            ? 'Could not open "$terminalPath" in SFTP: path does not exist'
            : 'Could not open "$terminalPath" in SFTP';
        _showTerminalLinkMessage(message);
      }
      return null;
    } on Object catch (error, stackTrace) {
      if (!mounted ||
          scope != _currentTerminalPathCacheScope() ||
          !identical(session, _activeSession())) {
        return null;
      }
      DiagnosticsLogService.instance.warning(
        'terminal',
        'sftp_path_resolution_failed',
        fields: {'errorType': error.runtimeType},
      );
      if (kDebugMode) {
        debugPrint(
          'Failed to resolve terminal file path "$terminalPath": $error',
        );
        debugPrint('$stackTrace');
      }
      if (isExplicitPath) {
        _showTerminalLinkMessage('Could not open "$terminalPath" in SFTP');
      }
      return null;
    }
  }
}
