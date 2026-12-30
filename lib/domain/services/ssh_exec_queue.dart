import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/foundation.dart';

import 'diagnostics_log_service.dart';

const _maxExecJobsPerConnection = 2;
const _maxLowPriorityExecJobsPerConnection = 1;
const _nativeChannelCapacityTimeout = Duration(seconds: 10);

final _execQueues = <int, _SshExecQueue>{};
final _sideChatSlots = <int, Future<void>>{};

/// Priority for queued SSH exec jobs.
enum SshExecPriority {
  /// User-visible or correctness-critical work.
  normal,

  /// Background prefetching and discovery work that should not crowd out UI.
  low,
}

/// Runs [operation] through a bounded per-connection SSH exec queue.
///
/// SSH exec channels are single-use, so this does not reuse a channel. Instead,
/// it bounds short-lived exec channels per connection, preserving room for the
/// terminal, tmux watcher, SFTP, and other long-lived channels.
/// Even when both native chat slots are occupied, one short command can run.
Future<T> runQueuedSshExec<T>(
  int connectionId,
  Future<T> Function() operation, {
  SshExecPriority priority = SshExecPriority.normal,
}) => _queueFor(connectionId).run(operation, priority: priority);

_SshExecQueue _queueFor(int id) =>
    _execQueues.putIfAbsent(id, () => _SshExecQueue(id));

/// Opens a native chat between short commands. Its slot stays occupied until
/// the SSH peer closes the channel, including across local detach requests.
Future<SSHSession> openNativeChatSshChannel(
  int connectionId,
  Future<SSHSession> Function() open,
) => _queueFor(connectionId).openNativeChat(open);

/// Holds one separate SSH channel per connection for a side chat. Counting it
/// as a second native attachment would leave no slot for short commands while
/// the main chat is open. Reopening waits for the previous channel to close.
Future<SSHSession> openSideChatSshChannel(
  int connectionId,
  Future<SSHSession> Function() open,
) async {
  while (true) {
    final previous = _sideChatSlots[connectionId];
    if (previous == null) break;
    await previous.timeout(_nativeChannelCapacityTimeout);
  }
  final released = Completer<void>();
  _sideChatSlots[connectionId] = released.future;
  void release() {
    if (identical(_sideChatSlots[connectionId], released.future)) {
      _sideChatSlots.remove(connectionId);
    }
    released.complete();
  }

  try {
    final channel = await open();
    channel.done.whenComplete(release).ignore();
    return channel;
  } on Object {
    release();
    rethrow;
  }
}

/// How long an abandoned channel may finish after EOF before it is destroyed.
const abandonedSshExecCloseGrace = Duration(seconds: 2);

/// Closes an exec or shell channel that nobody will read again.
///
/// [SSHSession.close] only sends EOF and waits for the peer, so a command that
/// ignores stdin EOF (a polling loop, a PTY shell) would keep its channel slot
/// forever. This sends EOF, waits up to [grace] for the peer to close, then
/// destroys the channel. A zero [grace] destroys it immediately.
Future<void> closeAbandonedSshExec(
  SSHSession session, {
  Duration grace = abandonedSshExecCloseGrace,
}) async {
  if (grace > Duration.zero) {
    session.close();
    try {
      await session.done.timeout(grace);
    } on TimeoutException {
      // The peer ignored EOF; destroy below frees the slot.
    }
  }
  session.channel.destroy();
}

/// Bounds channel creation and closes channels that arrive after the deadline.
/// Late opening failures are consumed without changing the timeout result.
///
/// Throws [SshExecStoppedException] when [stop] completes first, and then
/// closes a late channel as well.
Future<SSHSession> openSshExec(
  Future<SSHSession> opening,
  Duration timeout, {
  void Function(Object error, StackTrace stackTrace)? onLateError,
  Future<void>? stop,
}) {
  var waiting = true;
  Never abandon(Exception reason) {
    waiting = false;
    opening
        .then((session) => closeAbandonedSshExec(session, grace: Duration.zero))
        .then<void>(
          (_) {},
          onError: (Object error, StackTrace stackTrace) {
            onLateError?.call(error, stackTrace);
          },
        )
        .ignore();
    throw reason;
  }

  final opened = stop == null
      ? opening
      : Future.any([
          opening.whenComplete(() => waiting = false),
          stop.then(
            (_) => waiting ? abandon(const SshExecStoppedException()) : opening,
          ),
        ]);
  return opened.timeout(
    timeout,
    onTimeout: () => abandon(
      TimeoutException('Timed out opening SSH exec channel', timeout),
    ),
  );
}

/// Thrown for a command that its caller stopped.
class SshExecStoppedException implements Exception {
  /// Creates a stopped error.
  const SshExecStoppedException();

  @override
  String toString() => 'SshExecStoppedException';
}

/// Bounded UTF-8 output captured from a short-lived SSH exec channel.
typedef CappedSshExecOutput = ({String stdout, bool truncated, int? exitCode});

/// Optionally writes [stdin] to [exec] and closes it, then reads at most
/// [maxBytes] of stdout while discarding stderr.
///
/// Reaching [maxBytes] or [timeout] destroys the channel rather than draining
/// it, so large outputs or hung commands cannot tie up the connection. Throws
/// [TimeoutException] when the command does not finish within [timeout].
///
/// Throws [SshExecStoppedException] once [stop] completes. A command that takes
/// a [stop] is also sent `TERM` when it is left unfinished: a closed channel
/// alone only ends a command that writes output.
Future<CappedSshExecOutput> readCappedSshExecOutput(
  SSHSession exec, {
  required int maxBytes,
  required Duration timeout,
  List<int>? stdin,
  Future<void>? stop,
}) async {
  final bytes = BytesBuilder(copy: false);
  var truncated = false;
  var finished = false;
  final capReached = Completer<void>();
  final stdoutDone = Completer<void>();
  final stdout = exec.stdout.listen(null, cancelOnError: true)
    ..onData((chunk) {
      if (truncated) return;
      final remaining = maxBytes - bytes.length;
      if (chunk.length <= remaining) {
        bytes.add(chunk);
        return;
      }
      if (remaining > 0) {
        bytes.add(Uint8List.sublistView(chunk, 0, remaining));
      }
      truncated = true;
      if (!capReached.isCompleted) capReached.complete();
    })
    ..onDone(() {
      if (!stdoutDone.isCompleted) stdoutDone.complete();
    })
    ..onError((Object error, StackTrace stackTrace) {
      if (!stdoutDone.isCompleted) stdoutDone.completeError(error, stackTrace);
    });
  final stderr = exec.stderr.listen(
    (_) {},
    onError: (Object _) {},
    cancelOnError: true,
  );
  try {
    if (stdin != null) {
      exec.stdin.add(Uint8List.fromList(stdin));
      unawaited(exec.stdin.close().then<void>((_) {}, onError: (Object _) {}));
    }
    await Future.any<void>([
      Future.wait<void>([stdoutDone.future, exec.done]),
      capReached.future,
      if (stop != null) stop.then((_) => throw const SshExecStoppedException()),
    ]).timeout(timeout);
    finished = !truncated;
  } finally {
    await stdout.cancel();
    await stderr.cancel();
    if (finished) {
      exec.close();
    } else {
      if (stop != null) {
        try {
          exec.kill(SSHSignal.TERM);
        } on Object {
          // The channel is already gone, and the command's output with it.
        }
      }
      await closeAbandonedSshExec(exec, grace: Duration.zero);
    }
  }
  return (
    stdout: const Utf8Decoder(allowMalformed: true).convert(bytes.takeBytes()),
    truncated: truncated,
    exitCode: finished ? exec.exitCode : null,
  );
}

/// Clears queued exec state for tests.
@visibleForTesting
void resetQueuedSshExecsForTesting() {
  _execQueues.clear();
  _sideChatSlots.clear();
}

/// Returns the number of active queued exec jobs for tests.
@visibleForTesting
int activeQueuedSshExecCountForTesting(int connectionId) =>
    _execQueues[connectionId]?.activeCount ?? 0;

/// Returns the number of pending queued exec jobs for tests.
@visibleForTesting
int pendingQueuedSshExecCountForTesting(int connectionId) =>
    _execQueues[connectionId]?.pendingCount ?? 0;

class _SshExecQueue {
  _SshExecQueue(this.connectionId);

  final int connectionId;
  final _normalJobs = Queue<_QueuedSshExecJob<dynamic>>();
  final _lowJobs = Queue<_QueuedSshExecJob<dynamic>>();
  int _activeCount = 0;
  int _activeLowPriorityCount = 0;
  int _nextJobId = 0;
  int _openingNativeChats = 0;
  int _heldNativeChats = 0;

  int get _limit {
    final free = _maxExecJobsPerConnection - _heldNativeChats;
    // Open an attachment between commands, even before we know how many
    // sessions the peer will accept on this connection.
    return _openingNativeChats > 0 && free > 1 ? 1 : free;
  }

  Future<SSHSession> openNativeChat(Future<SSHSession> Function() open) async {
    _openingNativeChats++;
    try {
      return await run(
        () async {
          final channel = await open();
          _heldNativeChats++;
          channel.done.whenComplete(() {
            _heldNativeChats--;
            _drain();
            _evictIfIdle();
          }).ignore();
          return channel;
        },
        priority: SshExecPriority.normal,
        isNativeChat: true,
      );
    } finally {
      _openingNativeChats--;
      _drain();
      _evictIfIdle();
    }
  }

  void _evictIfIdle() {
    if (_heldNativeChats == 0 &&
        _openingNativeChats == 0 &&
        _activeCount == 0 &&
        pendingCount == 0 &&
        identical(_execQueues[connectionId], this)) {
      _execQueues.remove(connectionId);
    }
  }

  int get activeCount => _activeCount;

  int get pendingCount => _normalJobs.length + _lowJobs.length;

  Future<T> run<T>(
    Future<T> Function() operation, {
    required SshExecPriority priority,
    bool isNativeChat = false,
  }) {
    final job = _QueuedSshExecJob<T>(
      isNativeChat: isNativeChat,
      id: _nextJobId++,
      priority: priority,
      enqueuedAt: DateTime.now(),
      operation: operation,
    );
    switch (priority) {
      case SshExecPriority.normal:
        _normalJobs.add(job);
      case SshExecPriority.low:
        _lowJobs.add(job);
    }
    if (_activeCount >= _limit || pendingCount > 1) {
      DiagnosticsLogService.instance.debug(
        'ssh.exec_queue',
        'queued',
        fields: {
          'connectionId': connectionId,
          'jobId': job.id,
          'priority': priority.name,
          'activeCount': _activeCount,
          'pendingCount': pendingCount,
        },
      );
    }
    _drain();
    return job.future;
  }

  void _drain() {
    if (_heldNativeChats == _maxExecJobsPerConnection) {
      // A restored chat and a preload can hold both SSH channels for hours.
      // Let one short command through, even behind a waiting attachment.
      _QueuedSshExecJob<dynamic>? command;
      for (final jobs in [_normalJobs, _lowJobs]) {
        for (final job in jobs) {
          if (!job.isNativeChat) {
            command ??= job;
            continue;
          }
          job.capacityTimer ??= Timer(_nativeChannelCapacityTimeout, () {
            job.capacityTimer = null;
            if (_heldNativeChats == _maxExecJobsPerConnection &&
                jobs.remove(job)) {
              job.completer.completeError(
                TimeoutException(
                  'Both SSH native chat channels are occupied.',
                  _nativeChannelCapacityTimeout,
                ),
              );
            }
          });
        }
      }
      if (_activeCount == 0 && command != null) {
        (command.priority == SshExecPriority.normal ? _normalJobs : _lowJobs)
            .remove(command);
        _start(command);
      }
      return;
    }
    while (_activeCount < _limit) {
      final job = _takeNextJob();
      if (job == null) return;
      _start(job);
    }
  }

  _QueuedSshExecJob<dynamic>? _takeNextJob() {
    if (_normalJobs.isNotEmpty) {
      return _normalJobs.removeFirst();
    }
    if (_lowJobs.isEmpty ||
        _activeLowPriorityCount >= _maxLowPriorityExecJobsPerConnection) {
      return null;
    }
    return _lowJobs.removeFirst();
  }

  /// Starts [job] in the zone it was submitted from. A queued job is started
  /// by whichever job finishes first, and must not run, or log, in that job's
  /// zone (for example a diagnostics quiet scope).
  void _start(_QueuedSshExecJob<dynamic> job) =>
      job.zone.run(() => _startInZone(job));

  void _startInZone(_QueuedSshExecJob<dynamic> job) {
    job.capacityTimer?.cancel();
    _activeCount += 1;
    if (job.priority == SshExecPriority.low) {
      _activeLowPriorityCount += 1;
    }
    final startedAt = DateTime.now();
    DiagnosticsLogService.instance.debug(
      'ssh.exec_queue',
      'start',
      fields: {
        'connectionId': connectionId,
        'jobId': job.id,
        'priority': job.priority.name,
        'queuedMs': startedAt.difference(job.enqueuedAt).inMilliseconds,
        'activeCount': _activeCount,
        'pendingCount': pendingCount,
      },
    );
    unawaited(
      Future.sync(job.operation)
          .then<void>(
            job.completer.complete,
            onError: job.completer.completeError,
          )
          .whenComplete(() {
            _activeCount -= 1;
            if (job.priority == SshExecPriority.low) {
              _activeLowPriorityCount -= 1;
            }
            DiagnosticsLogService.instance.debug(
              'ssh.exec_queue',
              'complete',
              fields: {
                'connectionId': connectionId,
                'jobId': job.id,
                'priority': job.priority.name,
                'durationMs': DateTime.now()
                    .difference(startedAt)
                    .inMilliseconds,
                'activeCount': _activeCount,
                'pendingCount': pendingCount,
              },
            );
            _drain();
            _evictIfIdle();
          }),
    );
  }
}

class _QueuedSshExecJob<T> {
  _QueuedSshExecJob({
    required this.id,
    required this.priority,
    required this.enqueuedAt,
    required this.operation,
    required this.isNativeChat,
  });

  final int id;
  final SshExecPriority priority;
  final DateTime enqueuedAt;
  final bool isNativeChat;
  final Future<T> Function() operation;
  final completer = Completer<T>();

  /// Zone the job was submitted from.
  final Zone zone = Zone.current;

  Timer? capacityTimer;

  Future<T> get future => completer.future;
}
