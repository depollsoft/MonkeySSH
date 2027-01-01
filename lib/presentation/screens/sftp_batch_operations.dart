import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:dartssh2/dartssh2.dart';
import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as path;

import '../../app/theme.dart';
import '../../domain/services/remote_file_service.dart';
import 'sftp_browser_logic.dart';

/// How one item in a batch ended.
enum SftpBatchOutcome {
  /// The action completed for this item.
  done,

  /// The action failed for this item.
  failed,

  /// The item was not attempted, or was cancelled part-way.
  skipped,
}

/// Result for one item of a batch action.
@immutable
class SftpBatchItemResult {
  /// Creates a result.
  const SftpBatchItemResult(this.name, this.outcome, {this.detail});

  /// File name shown to the user.
  final String name;

  /// How the item ended.
  final SftpBatchOutcome outcome;

  /// Short reason for a failure or skip.
  final String? detail;
}

/// Everything a batch did, plus the first error for logging.
@immutable
class SftpBatchReport {
  /// Creates a report.
  const SftpBatchReport(
    this.results, {
    this.firstError,
    this.cancelled = false,
    this.warning,
    this.unconfirmed = false,
    this.unanswered = false,
  });

  /// Per-item results in the order the items were given.
  final List<SftpBatchItemResult> results;

  /// The failure that came first in time, used for telemetry categories and
  /// diagnostics.
  final Object? firstError;

  /// Whether the user cancelled the batch.
  final bool cancelled;

  /// A batch-wide warning that applies even after a successful publication.
  final String? warning;

  /// Whether a file may be uploaded although no answer said so.
  final bool unconfirmed;

  /// Whether the server stopped answering for any item, as some do when too
  /// much is asked of them at once.
  final bool unanswered;

  /// Number of items that completed.
  int get doneCount =>
      results.where((result) => result.outcome == SftpBatchOutcome.done).length;

  /// Whether every item completed.
  bool get allDone => doneCount == results.length;
}

/// Thrown from a batch step when the user cancelled it.
class SftpBatchCancelledException implements Exception {
  /// Creates the exception.
  const SftpBatchCancelledException();

  @override
  String toString() => 'Cancelled';
}

/// Thrown from a batch step to fail that item with a specific [detail].
///
/// It counts as a failure even after Cancel, unlike other errors, so a step
/// can report what an interrupted item left behind.
class SftpBatchItemFailure implements Exception {
  /// Creates the failure.
  const SftpBatchItemFailure(this.detail, {this.cause});

  /// A request that changes the server failed with [cause]. Without an answer
  /// nobody knows whether it was carried out, so [mayBe] says what to expect.
  SftpBatchItemFailure.sent(Object this.cause, String mayBe)
    : detail = cause is SftpStatusError
          ? describeSftpBatchError(cause)
          : '${describeSftpBatchError(cause)}. $mayBe';

  /// Short, path-free reason shown for the item.
  final String detail;

  /// The error behind this failure, if there is one.
  final Object? cause;

  @override
  String toString() => detail;
}

/// Thrown from a batch step to skip that item with a [detail].
class SftpBatchItemSkipped implements Exception {
  /// Creates the skip.
  const SftpBatchItemSkipped(this.detail);

  /// Short, path-free reason shown for the item.
  final String detail;

  @override
  String toString() => detail;
}

/// Most files a batch works on at once.
///
/// Each file costs one or more round trips however small it is, so on a
/// distant server one at a time is mostly waiting.
const sftpBatchWidth = 16;

/// Most bytes of files a batch transfers at once. More hardly saves time, but
/// has a terminal on the same connection wait longer for its turn. Larger
/// files go one at a time, since each already fills the connection by itself.
const sftpBatchBytes = 2 * 1024 * 1024;

/// An item of a batch that is being worked on.
class _SftpBatchItem {
  _SftpBatchItem(this.name, this.totalBytes);

  final String name;
  final int? totalBytes;
  int bytes = 0;
  bool finishes = false;

  double get fraction => switch (totalBytes) {
    final total? when total > 0 => (bytes / total).clamp(0.0, 1.0),
    _ => 0.0,
  };
}

/// Live state of a running batch for [SftpBatchProgressBar].
class SftpBatchProgress extends ChangeNotifier {
  /// Creates progress for [total] items described by [verb], such as
  /// `Uploading`.
  SftpBatchProgress({
    required this.verb,
    required this.total,
    this.cancellable = true,
    this.indeterminate = false,
  });

  /// Present participle shown in the bar.
  final String verb;

  /// Number of items in the batch.
  final int total;

  /// Whether the bar offers a cancel button.
  final bool cancellable;

  /// Whether progress cannot be measured, as for a remote extraction.
  final bool indeterminate;

  final _cancelListeners = <VoidCallback>[];
  // Items being worked on, the one that started first in front.
  final _running = <int, _SftpBatchItem>{};
  int _started = 0;
  String? _currentName;
  double _fraction = 0;
  bool _cancelRequested = false;

  /// Number of items that ended. With one item at a time, this is the
  /// zero-based index of the item in progress.
  int get index => _started - _running.length;

  /// Number of items in progress.
  int get runningCount => _running.length;

  /// Name of the item in progress; with several, of the one that started
  /// first.
  String? get currentName => _currentName;

  /// Whether the user asked to stop.
  bool get cancelRequested => _cancelRequested;

  /// Whether a current item runs to the end after Cancel, which then stops
  /// the batch before the next item.
  bool get currentItemFinishes => finishingCount > 0;

  /// Number of items in progress that run to the end after Cancel.
  int get finishingCount =>
      _running.values.where((item) => item.finishes).length;

  /// Overall completion between 0 and 1, counting bytes of the current items
  /// when their size is known. It never goes back, not even when an item has
  /// to start over.
  double get fraction => total == 0 ? 1 : _fraction;

  /// Marks item [index] named [name] as started. Items start in order, and
  /// each one counts as running until [end].
  void start(int index, String name, {int? totalBytes}) {
    _started = math.max(_started, index + 1);
    _running[index] = _SftpBatchItem(name, totalBytes);
    _changed();
  }

  /// Marks item [index] as ended, or as given up when [cancelled].
  void end(int index, {bool cancelled = false}) {
    _running.remove(index);
    if (cancelled) _started--;
    _changed();
  }

  /// Marks item [index], or the current item, as one that Cancel must not
  /// interrupt, such as an upload writing over a file that already existed.
  void finishCurrentItem({int? index}) {
    _running[index ?? _running.keys.lastOrNull]?.finishes = true;
    notifyListeners();
  }

  /// Records bytes moved for item [index], or for the current item.
  void updateBytes(int bytes, {int? index}) {
    final item = index == null ? _running.values.lastOrNull : _running[index];
    if (item == null) return;
    item.bytes = bytes;
    _changed();
  }

  void _changed() {
    if (_running.isNotEmpty) _currentName = _running.values.first.name;
    final done = _running.values.fold(
      index.toDouble(),
      (sum, item) => sum + item.fraction,
    );
    _fraction = math.max(_fraction, (done / total).clamp(0.0, 1.0));
    notifyListeners();
  }

  /// Requests cancellation and runs registered cancel callbacks.
  void cancel() {
    if (_cancelRequested) return;
    _cancelRequested = true;
    for (final listener in List.of(_cancelListeners)) {
      listener();
    }
    notifyListeners();
  }

  /// Runs [listener] when the batch is cancelled; returns a remover.
  VoidCallback onCancel(VoidCallback listener) {
    _cancelListeners.add(listener);
    return () => _cancelListeners.remove(listener);
  }

  /// Throws [SftpBatchCancelledException] once cancellation was requested.
  void throwIfCancelled() {
    if (_cancelRequested) throw const SftpBatchCancelledException();
  }
}

// Nothing has changed under the file's own name. Drain the pool before trying
// it once more, as what it was: a new file never becomes a replacement.
class _NeedsToRunAlone implements Exception {
  const _NeedsToRunAlone(this.cause);

  // A second refusal must report the server's error, not the retry signal.
  final Object cause;
}

bool _isConnectionLoss(Object error) =>
    error is SSHError || error is SftpAbortError || error is SocketException;

bool _isUnanswered(Object error) =>
    _isConnectionLoss(error) || error is TimeoutException;

// An answer that is no proper status leaves the outcome open as well.
bool _isUnconfirmed(Object error) =>
    _isUnanswered(error) || (error is SftpError && error is! SftpStatusError);

/// Runs [run] for each item and records per-item results in the order given.
///
/// Items start in order, up to [width] at once. With [sizeOf], those running
/// together stay within [sftpBatchBytes]; an item larger than that, or of
/// unknown size, runs by itself. Enable [retryRefused] only for safe reads.
/// A generic refusal during overlapping reads can mean too many open
/// handles. Retry that read once with no other files running.
/// If that works for any of those refused, the batch goes on with half as many
/// at once.
///
/// Items that [clash] never run together, so that the one given first is done
/// with before the other one starts.
///
/// A cancellation marks the interrupted and remaining items as skipped. With
/// [stopOnFailure], the first failure skips the remaining items too, and a
/// lost connection or a closed [sftp] always does. Either way, items that are
/// running come to their own end first.
Future<SftpBatchReport> runSftpBatch<T>({
  required List<T> items,
  required String Function(T item) nameOf,
  required Future<void> Function(T item, int index) run,
  required SftpBatchProgress progress,
  SftpClient? sftp,
  bool stopOnFailure = false,
  String stoppedDetail = 'Not attempted',
  int width = 1,
  bool retryRefused = false,
  int? Function(T item, int index)? sizeOf,
  bool Function(T first, T second)? clash,
}) async {
  final results = List<SftpBatchItemResult?>.filled(items.length, null);
  final running = <int, Future<void>>{};
  // Items that wait for a second try by themselves.
  final refused = <int>[];
  var tooMany = false;
  Object? firstError;
  var unanswered = false;
  var cancelled = false;
  var stopped = false;
  var limit = width;

  int sizeAt(int index) =>
      sizeOf == null ? 0 : sizeOf(items[index], index) ?? sftpBatchBytes + 1;
  bool fits(int index) =>
      running.isEmpty ||
      (running.length < limit &&
          running.keys.fold(sizeAt(index), (sum, i) => sum + sizeAt(i)) <=
              sftpBatchBytes &&
          !(clash != null &&
              running.keys.any((i) => clash(items[i], items[index]))));

  var next = 0;
  Future<void> attempt(int index, {bool retry = false}) async {
    // Width is only a ceiling. The byte budget can keep files serial.
    // A peer either existed on entry or started before this attempt ended.
    final hadPeer = running.isNotEmpty;
    final name = nameOf(items[index]);
    void record(
      SftpBatchOutcome outcome, {
      String? detail,
      bool interrupted = false,
    }) {
      results[index] = SftpBatchItemResult(name, outcome, detail: detail);
      progress.end(index, cancelled: interrupted);
    }

    progress.start(index, name);
    try {
      progress.throwIfCancelled();
      // A long transfer may make progress for hours, but never wait
      // indefinitely for a server that has gone silent.
      await SftpClient.withRequestTimeout(
        const Duration(minutes: 2),
        () => run(items[index], index),
      );
      record(SftpBatchOutcome.done);
    } on SftpBatchItemSkipped catch (skip) {
      record(SftpBatchOutcome.skipped, detail: skip.detail);
    } on Object catch (thrown) {
      final error = thrown is _NeedsToRunAlone ? thrown.cause : thrown;
      final cause = error is SftpBatchItemFailure
          ? error.cause ?? error
          : error;
      // The client closes itself after a packet that makes no sense, and then
      // fails with whatever error that packet caused.
      final lost = _isConnectionLoss(cause) || (sftp?.isClosed ?? false);
      unanswered |= lost || _isUnanswered(cause);
      if (isSftpBatchCancellation(error) ||
          (progress.cancelRequested &&
              error is! SftpBatchItemFailure &&
              error is! RemoteFileRefusedException)) {
        cancelled = true;
        record(
          SftpBatchOutcome.skipped,
          detail: 'Cancelled',
          interrupted: true,
        );
      } else if (!lost &&
          !retry &&
          (thrown is _NeedsToRunAlone ||
              (retryRefused &&
                  (hadPeer || next > index + 1) &&
                  error is SftpStatusError &&
                  error.code == SftpStatusCode.failure))) {
        refused.add(index);
        progress.start(index, name);
      } else {
        firstError ??= cause;
        record(SftpBatchOutcome.failed, detail: describeSftpBatchError(error));
        if (progress.cancelRequested) cancelled = true;
        // Nothing was asked of the server for the items that are left.
        if (stopOnFailure || lost) stopped = true;
      }
    }
  }

  for (;;) {
    if (!stopped && !cancelled && !progress.cancelRequested) {
      // Cleanup can lose the channel after the item itself succeeded. Do
      // not start a retry or attribute a failure to an untouched file.
      if ((next < items.length || refused.isNotEmpty) &&
          (sftp?.isClosed ?? false)) {
        stopped = true;
        unanswered = true;
        firstError ??= SftpAbortError('SFTP channel closed');
      } else if (refused.isEmpty) {
        if (next < items.length && fits(next)) {
          final index = next++;
          running[index] = attempt(index).whenComplete(() {
            running.remove(index);
          });
          continue;
        }
      } else if (running.isEmpty) {
        final index = refused.removeAt(0);
        await attempt(index, retry: true);
        tooMany |= results[index]?.outcome == SftpBatchOutcome.done;
        if (refused.isEmpty && tooMany) {
          limit = math.max(1, limit ~/ 2);
          tooMany = false;
        }
        continue;
      }
    }
    if (running.isEmpty) break;
    await Future.any(running.values);
  }

  for (final index in refused) {
    progress.end(index, cancelled: true);
  }
  if (progress.cancelRequested && results.contains(null)) cancelled = true;
  return SftpBatchReport(
    [
      for (final (index, result) in results.indexed)
        result ??
            SftpBatchItemResult(
              nameOf(items[index]),
              SftpBatchOutcome.skipped,
              detail: cancelled ? 'Cancelled' : stoppedDetail,
            ),
    ],
    firstError: firstError,
    cancelled: cancelled,
    unanswered: unanswered,
  );
}

/// Whether [error] reports a user cancellation.
bool isSftpBatchCancellation(Object error) =>
    error is SftpBatchCancelledException ||
    error is RemoteFileDownloadCancelledException;

/// Short, path-free reason for a failed batch item.
String describeSftpBatchError(Object error) => switch (error) {
  SftpBatchItemFailure(:final detail) => detail,
  RemoteFileRefusedException(:final message) => message,
  SftpStatusError(code: SftpStatusCode.noSuchFile) => 'No longer exists',
  SftpStatusError(code: SftpStatusCode.permissionDenied) => 'Permission denied',
  SftpStatusError() => 'The server refused it',
  TimeoutException() => 'Timed out',
  FileSystemException() => 'Could not save it on this device',
  SSHError() || SftpAbortError() || SocketException() => 'Connection lost',
  _ => 'Failed',
};

/// One-line summary such as `Deleted 2 of 3 files. 1 failed.`
String sftpBatchSummary(String pastVerb, SftpBatchReport report) {
  final total = report.results.length;
  final done = report.doneCount;
  final noun = total == 1 ? 'file' : 'files';
  if (report.allDone) return '$pastVerb $total $noun';
  final failed = report.results
      .where((result) => result.outcome == SftpBatchOutcome.failed)
      .length;
  final skipped = report.results
      .where((result) => result.outcome == SftpBatchOutcome.skipped)
      .length;
  final parts = [
    if (failed > 0) '$failed failed',
    if (report.cancelled) 'Cancelled' else if (skipped > 0) '$skipped skipped',
  ];
  return '$pastVerb $done of $total $noun. ${parts.join(', ')}.';
}

final _unsafeLocalNameCharacters = RegExp(r'[\\/:*?"<>|\x00-\x1F]');
final _reservedWindowsNames = RegExp(
  r'^(con|prn|aux|nul|com[0-9¹²³]|lpt[0-9¹²³])(\..*)?$',
  caseSensitive: false,
);

/// A file name for [remoteName] that is a single safe entry on any local
/// file system.
///
/// POSIX file names may hold `\`, `:` and other characters Windows treats as
/// separators, drive markers or wildcards; those become `_`. Trailing dots
/// and spaces, `.`/`..` and Windows device names are neutralised too.
String safeLocalFileName(String remoteName) {
  var name = remoteName.replaceAll(_unsafeLocalNameCharacters, '_');
  name = name.replaceAll(RegExp(r'[. ]+$'), '');
  if (name.isEmpty || name == '.' || name == '..') return 'file';
  if (_reservedWindowsNames.hasMatch(name)) return '_$name';
  return name;
}

/// A path for [remoteName] inside [directory] that does not exist yet:
/// `name`, then `name (2)` and so on, keeping the extension last.
///
/// The name passes through [safeLocalFileName] first, and the result is
/// checked to stay inside [directory]. [exists] and [context] can be
/// replaced in tests.
String freeLocalExportPath(
  String directory,
  String remoteName, {
  bool Function(String path)? exists,
  path.Context? context,
}) {
  final paths = context ?? path.context;
  final isTaken =
      exists ??
      (candidate) =>
          FileSystemEntity.typeSync(candidate, followLinks: false) !=
          FileSystemEntityType.notFound;
  final name = safeLocalFileName(remoteName);
  final extension = paths.extension(name);
  final stem = name.substring(0, name.length - extension.length);
  for (var attempt = 1; ; attempt++) {
    final candidate = paths.join(
      directory,
      attempt == 1 ? name : '$stem ($attempt)$extension',
    );
    if (!paths.isWithin(directory, candidate)) {
      throw FileSystemException('Export name leaves the folder', directory);
    }
    if (!isTaken(candidate)) return candidate;
  }
}

/// A path from [freeLocalExportPath] that this call has created, empty, with
/// an exclusive create. A file that appears between the check and the copy
/// is therefore never replaced; the copy writes over the reservation instead.
/// [exists] can be replaced in tests.
String reserveLocalExportPath(
  String directory,
  String remoteName, {
  bool Function(String path)? exists,
}) {
  final raced = <String>{};
  bool isTaken(String candidate) =>
      raced.contains(candidate) ||
      (exists ??
          (path) =>
              FileSystemEntity.typeSync(path, followLinks: false) !=
              FileSystemEntityType.notFound)(candidate);
  for (;;) {
    final candidate = freeLocalExportPath(
      directory,
      remoteName,
      exists: isTaken,
    );
    try {
      File(candidate).createSync(exclusive: true);
      return candidate;
    } on PathExistsException {
      raced.add(candidate);
    }
  }
}

/// A file that [downloadSftpFiles] saved, with its place in the batch.
typedef SftpDownloadedFile = ({int index, File file, String displayName});

/// Downloads [files] into [folder], several at once, and returns the saved
/// ones in the order of [files].
///
/// Every file gets a platform-safe name of its own in the one folder:
/// same-named files from two remote folders stay apart (the iOS share sheet
/// and destination folders identify files by base name), and names holding
/// `\\` or `:` cannot point outside it.
Future<(SftpBatchReport, List<SftpDownloadedFile>)> downloadSftpFiles({
  required SftpClient sftp,
  required RemoteFileService service,
  required List<RemoteFileSelection> files,
  required String Function(RemoteFileSelection file) nameOf,
  required Directory folder,
  required SftpBatchProgress progress,
  int width = sftpBatchWidth,
}) async {
  final saved = <int, File>{};
  final report = await runSftpBatch<RemoteFileSelection>(
    items: files,
    nameOf: nameOf,
    progress: progress,
    sftp: sftp,
    width: width,
    retryRefused: true,
    sizeOf: (file, _) => file.sizeBytes,
    run: (file, index) async {
      progress
        ..start(index, file.displayName, totalBytes: file.sizeBytes)
        ..throwIfCancelled();
      final local = File(reserveLocalExportPath(folder.path, file.displayName));
      final cancelToken = RemoteFileDownloadCancelToken();
      final removeCancel = progress.onCancel(cancelToken.cancel);
      try {
        await service.downloadFile(
          sftp: sftp,
          remotePath: file.remotePath,
          localPath: local.path,
          onProgress: (bytes) => progress.updateBytes(bytes, index: index),
          cancelToken: cancelToken,
        );
        saved[index] = local;
      } on Object {
        try {
          local.deleteSync();
        } on FileSystemException {
          // Temporary storage may already have removed it.
        }
        rethrow;
      } finally {
        removeCancel();
      }
    },
  );
  return (
    report,
    [
      for (final (index, file) in files.indexed)
        if (saved[index] case final local?)
          (index: index, file: local, displayName: file.displayName),
    ],
  );
}

/// Deletes [files], up to [width] at once. Nothing can take back a request
/// that was sent, so each file is reported by the answer it got, also after
/// Cancel.
Future<SftpBatchReport> deleteSftpFiles({
  required SftpClient sftp,
  required List<RemoteFileSelection> files,
  required SftpBatchProgress progress,
  int width = sftpBatchWidth,
}) => runSftpBatch<RemoteFileSelection>(
  items: files,
  nameOf: (file) => file.displayName,
  progress: progress,
  sftp: sftp,
  width: width,
  run: (file, _) async {
    try {
      await sftp.remove(file.remotePath);
    } on Object catch (error) {
      throw SftpBatchItemFailure.sent(error, 'It may be deleted already');
    }
  },
);

/// Moves [files] into the remote folder [destination], up to [width] at once
/// and never onto a name that is taken there.
Future<SftpBatchReport> moveSftpFiles({
  required SftpClient sftp,
  required List<RemoteFileSelection> files,
  required String destination,
  required SftpBatchProgress progress,
  int width = sftpBatchWidth,
}) {
  Future<void> move(RemoteFileSelection file, int index) async {
    if (parentSftpPath(file.remotePath) == destination) {
      throw const SftpBatchItemSkipped('Already in this folder');
    }
    final target = joinRemotePath(destination, file.displayName);
    if (await RemoteFileService.exists(sftp, target)) {
      // posix-rename would replace it, so never rename onto a name.
      throw const SftpBatchItemFailure(_nameTaken);
    }
    progress.throwIfCancelled();
    try {
      // Never fall back to an overwriting rename after a refusal.
      await sftp.renameNoReplace(file.remotePath, target);
    } on Object catch (error) {
      if (!progress.cancelRequested &&
          error is SftpStatusError &&
          await RemoteFileService.exists(sftp, target)) {
        throw const SftpBatchItemFailure(_nameTaken);
      }
      throw SftpBatchItemFailure.sent(error, 'It may be moved already');
    }
  }

  return runSftpBatch<RemoteFileSelection>(
    items: files,
    nameOf: (file) => file.displayName,
    progress: progress,
    sftp: sftp,
    width: width,
    // Two files that get one name both find it free if they ask at the same
    // time, and one would replace the other.
    clash: (first, second) =>
        mayBeSameFileName(first.displayName, second.displayName),
    run: move,
  );
}

/// Uploads [files] into the remote folder [destination], up to [width] at
/// once. The first failure stops the batch: the rest usually fail the same
/// way, and a dropped connection would otherwise report every file.
Future<SftpBatchReport> uploadSftpFiles({
  required SftpClient sftp,
  required RemoteFileService service,
  required List<PlatformFile> files,
  required String destination,
  required SftpBatchProgress progress,
  int width = sftpBatchWidth,
}) async {
  // Progress falls back to counting files for one of unknown size.
  Future<int?> sizeOf(PlatformFile file) async {
    try {
      final value = await file.length();
      return value != null && value >= 0 ? value : null;
    } on Exception {
      return null;
    }
  }

  // Reject a stale size before a growing file can occupy another
  // transfer's reservation. A shorter read must not publish a partial file.
  Stream<List<int>> checkedStream(PlatformFile file, int? reserved) async* {
    var read = 0;
    const changed = RemoteFileRefusedException('The local file size changed.');
    await for (final bytes in file.readAsByteStream()) {
      read += bytes.length;
      if (reserved != null && read > reserved) throw changed;
      yield bytes;
    }
    if (reserved != null && read != reserved) throw changed;
  }

  var cleanupFailed = false;
  var cleanupUnanswered = false;
  var unconfirmed = false;
  final sizes = await Future.wait(files.map(sizeOf));
  // Only a hard link publishes the finished file without relying on a
  // server's plain rename refusing existing names. Otherwise create one
  // file at a time, exclusively. Never retry an uncertain publication.
  var stage = false;
  // A published file stays confirmed. Stop staging more files if cleanup
  // failed, and reduce the next batch only when an answer was lost.
  void cleanupFailure(Object? error) {
    stage = false;
    cleanupFailed = true;
    cleanupUnanswered |=
        sftp.isClosed || (error != null && _isUnanswered(error));
  }

  int? stagingOwner;
  final createOnly = <int>{};
  // Files that a refused first try would have replaced, as they were then.
  final replacing = <int, SftpFileAttrs>{};
  Object? setupFailure;
  if (width > 1 && files.length > 1 && !progress.cancelRequested) {
    try {
      if (await withUploadReplyLimit(sftp, () => sftp.supportsHardLink)) {
        stagingOwner = await RemoteFileService.batchStagingOwner(
          sftp,
          destination,
          checkCancelled: progress.throwIfCancelled,
        );
        stage = true;
      }
    } on RemoteFileRefusedException {
      // Do not publish by path where another account can swap our names.
      stage = false;
    } on Object catch (error) {
      setupFailure = error;
    }
  }
  Future<void> upload(PlatformFile file, int index) async {
    if (setupFailure case final failure?) return Future<void>.error(failure);
    final stageNew = stage;
    final totalBytes = sizes[index];
    progress
      ..start(index, file.name, totalBytes: totalBytes)
      ..throwIfCancelled();
    final remotePath = joinRemotePath(destination, file.name);
    final found =
        replacing[index] ??
        await withUploadReplyLimit(sftp, () => _statOrNull(sftp, remotePath));
    progress.throwIfCancelled();
    if (found != null) {
      if (createOnly.contains(index)) {
        throw const SftpBatchItemFailure(_nameTaken);
      }
      progress.finishCurrentItem(index: index);
    }
    final stagedPath = stageNew && found == null
        ? joinRemotePath(
            destination,
            '.monkeyssh-upload-'
            '${math.Random.secure().nextInt(1 << 32).toRadixString(16)}'
            '${math.Random.secure().nextInt(1 << 32).toRadixString(16)}',
          )
        : null;
    var publishing = false;
    var wroteBytes = false;
    // Without a first byte, a refusal of an empty replacement can be the last
    // step as well.
    var begun = found != null && (totalBytes ?? 0) == 0;
    try {
      await service.uploadStream(
        sftp: sftp,
        remotePath: stagedPath ?? remotePath,
        stream: checkedStream(file, totalBytes),
        createOnly: found == null,
        staging: stagedPath == null ? null : (owner: stagingOwner),
        replacing: found,
        beforeWrite: () {
          begun = true;
          if (found == null) progress.throwIfCancelled();
        },
        onCleanupFailed: cleanupFailure,
        onProgress: (uploadedBytes) {
          wroteBytes = uploadedBytes > 0;
          if (found == null &&
              (totalBytes == null || uploadedBytes < totalBytes)) {
            progress.throwIfCancelled();
          }
          progress.updateBytes(uploadedBytes, index: index);
        },
      );
      if (stagedPath != null) {
        try {
          if (!wroteBytes) progress.throwIfCancelled();
          publishing = true;
          try {
            await withUploadReplyLimit(
              sftp,
              () => sftp.hardLink(stagedPath, remotePath),
            );
          } on SftpStatusError catch (error) {
            if (error.code == SftpStatusCode.eof ||
                error.code == SftpStatusCode.connectionLost ||
                error.code == SftpStatusCode.noConnection) {
              throw const RemoteUploadUnconfirmed();
            }
            rethrow;
          } on Object {
            throw const RemoteUploadUnconfirmed();
          }
        } on SftpStatusError catch (error) {
          if (await withUploadReplyLimit(
            sftp,
            () => RemoteFileService.exists(sftp, remotePath),
          )) {
            throw const SftpBatchItemFailure(_nameTaken);
          }
          // Only definite rejections are safe to retry. A lost answer
          // may mean the link already exists, even after a later deletion.
          if (error.code == SftpStatusCode.opUnsupported ||
              error.code == SftpStatusCode.permissionDenied) {
            stage = false;
            createOnly.add(index);
            throw _NeedsToRunAlone(error);
          }
          rethrow;
        } finally {
          try {
            await withUploadReplyLimit(sftp, () => sftp.remove(stagedPath));
          } on Object catch (error) {
            cleanupFailure(error);
          }
        }
      }
    } on RemoteStagingOwnerMismatch catch (error) {
      // Nothing was written. Leave the untrusted name alone. All pending
      // files must drain before trying a new, exclusive destination.
      stage = false;
      cleanupFailed = true;
      createOnly.add(index);
      throw _NeedsToRunAlone(error);
    } on RemoteUploadUnconfirmed {
      unconfirmed = true;
      rethrow;
    } on RemoteFileRefusedException {
      rethrow;
    } on Object catch (error) {
      if (stageNew &&
          // The attributes of a link say nothing about the file behind it.
          !(found?.isSymbolicLink ?? false) &&
          !begun &&
          !publishing &&
          !progress.cancelRequested &&
          error is SftpStatusError &&
          error.code == SftpStatusCode.failure) {
        // Refused before its first byte, as by a server that has too many
        // files open. Nothing was published or replaced.
        found == null ? createOnly.add(index) : replacing[index] = found;
        throw _NeedsToRunAlone(error);
      }
      // The hidden copy may exist even if creating it got no answer.
      if ((_isUnconfirmed(error) || sftp.isClosed) &&
          (stagedPath != null || found != null)) {
        cleanupFailed = true;
      }
      if (!progress.cancelRequested || (found == null && !publishing)) rethrow;
      throw SftpBatchItemFailure(describeSftpBatchError(error), cause: error);
    }
  }

  final report = await runSftpBatch<PlatformFile>(
    items: files,
    nameOf: (file) => file.name,
    progress: progress,
    sftp: sftp,
    stopOnFailure: true,
    stoppedDetail: 'Not uploaded',
    width: stage ? width : 1,
    sizeOf: (_, index) => sizes[index],
    // The later one of two files with one name replaces the earlier one.
    clash: (first, second) =>
        !stage || mayBeSameFileName(first.name, second.name),
    run: upload,
  );
  if (!unconfirmed && !cleanupFailed) return report;
  return SftpBatchReport(
    report.results,
    firstError: report.firstError,
    cancelled: report.cancelled,
    warning: [
      if (unconfirmed) 'Upload unconfirmed. Reconnect and check the destination before retrying.',
      if (cleanupFailed) 'Temporary files may remain. Check for hidden names that start with .monkeyssh-.',
    ].join(' '),
    unconfirmed: unconfirmed,
    unanswered: report.unanswered || unconfirmed || cleanupUnanswered,
  );
}

const _nameTaken = 'A file with this name is already here';

/// What is at [path] itself, or null if there is nothing.
Future<SftpFileAttrs?> _statOrNull(SftpClient sftp, String path) async {
  try {
    return await sftp.stat(path, followLink: false);
  } on SftpStatusError catch (error) {
    if (error.code == SftpStatusCode.noSuchFile) return null;
    rethrow;
  }
}

/// Whether some host may take [first] and [second] for the same file name.
///
/// Many hosts ignore case. Some also ignore how an accented letter is encoded,
/// invisible characters, or dots and spaces at the end, so names with any of
/// that are taken for the same unless their digits differ. And Windows gives
/// long names a second, short one, such as `NOTES~1.TXT`.
bool mayBeSameFileName(String first, String second) {
  if (first.toLowerCase() == second.toLowerCase()) return true;
  if (_plainFileName.hasMatch(first) && _plainFileName.hasMatch(second)) {
    return false;
  }
  if (_unclearFileName.hasMatch(first) || _unclearFileName.hasMatch(second)) {
    return true;
  }
  String digits(String name) => name.replaceAll(_notDigits, '');
  return digits(first) == digits(second);
}

// Only characters that hosts can take for no other than their own capital or
// small letter, and no dot or space at the end: ASCII without `~`, Latin and
// Cyrillic letters, kana, and Chinese and Korean characters.
final _plainFileName = RegExp(
  r'^[ -}\u00C0-\u00DE\u00E0-\u012F\u0134-\u013E\u0141-\u0148\u014A-\u017E'
  r'\u0400-\u045F\u3041-\u3096\u30A1-\u30FA\u30FC\u4E00-\u9FFF'
  r'\uAC00-\uD7A3]*(?<![. ])$',
);
// A short name, or digits that may stand for others.
final _unclearFileName = RegExp(r'~|(?![0-9])\p{N}', unicode: true);
final _notDigits = RegExp('[^0-9]+');

/// Shows per-file results for a batch.
Future<void> showSftpBatchResults(
  BuildContext context, {
  required String title,
  required SftpBatchReport report,
}) => showDialog<void>(
  context: context,
  builder: (context) => AlertDialog(
    title: Text(title),
    scrollable: true,
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final result in report.results) _SftpBatchResultRow(result),
      ],
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('Close'),
      ),
    ],
  ),
);

class _SftpBatchResultRow extends StatelessWidget {
  const _SftpBatchResultRow(this.result);

  final SftpBatchItemResult result;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final (icon, color, label) = switch (result.outcome) {
      SftpBatchOutcome.done => (
        Icons.check_circle_outline,
        colorScheme.primary,
        'Done',
      ),
      SftpBatchOutcome.failed => (
        Icons.error_outline,
        colorScheme.error,
        'Failed',
      ),
      SftpBatchOutcome.skipped => (
        Icons.remove_circle_outline,
        colorScheme.onSurfaceVariant,
        'Skipped',
      ),
    };
    final status = result.detail == null ? label : '$label: ${result.detail}';
    return Semantics(
      container: true,
      label: '${result.name}, $status',
      child: ExcludeSemantics(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(icon, size: 20, color: color),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      result.name,
                      style: FluttyTheme.monoStyle.copyWith(
                        color: colorScheme.onSurface,
                      ),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    Text(
                      status,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: result.outcome == SftpBatchOutcome.failed
                            ? colorScheme.error
                            : colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Shared frame for the browser's bottom panels.
class SftpBottomPanel extends StatelessWidget {
  /// Creates a panel with a mono [title], a [summary] line and [actions].
  const SftpBottomPanel({
    required this.title,
    required this.summary,
    required this.actions,
    this.child,
    this.summaryIsMachineText = false,
    this.titleIsLive = false,
    super.key,
  });

  /// Lowercase mono heading, such as `3 selected`.
  final String title;

  /// Whether screen readers announce [title] when it changes, as for
  /// progress.
  final bool titleIsLive;

  /// Explanation under the heading.
  final String summary;

  /// Buttons laid out in a row that shares the width.
  final List<Widget> actions;

  /// Optional content between the summary and the buttons.
  final Widget? child;

  /// Whether [summary] is a file name, set in mono like other machine text.
  final bool summaryIsMachineText;

  /// Widest the action row grows; on tablets it sits at the trailing edge
  /// instead of spreading a few labels across the whole panel.
  static const _maxActionsWidth = 480.0;

  /// Lays the actions out in one row, or two per row when large text would
  /// clip their labels.
  List<Widget> _actionRows(BuildContext context) {
    final largeText = MediaQuery.textScalerOf(context).scale(14) > 18;
    final perRow = largeText && actions.length > 2 ? 2 : actions.length;
    return [
      for (var start = 0; start < actions.length; start += perRow) ...[
        if (start > 0) const SizedBox(height: 8),
        Row(
          children: [
            for (final (index, action)
                in actions.skip(start).take(perRow).indexed) ...[
              if (index > 0) const SizedBox(width: 8),
              Expanded(child: action),
            ],
          ],
        ),
      ],
    ];
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Material(
      color: theme.colorScheme.surfaceContainerHighest,
      child: SafeArea(
        top: false,
        child: Align(
          heightFactor: 1,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 960),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Semantics(
                    liveRegion: titleIsLive,
                    child: Text(
                      title,
                      style: FluttyTheme.displayMono(
                        fontSize: 16,
                        color: theme.colorScheme.onSurface,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    summary,
                    style: summaryIsMachineText
                        ? FluttyTheme.monoStyle.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          )
                        : theme.textTheme.bodyMedium?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                    // File names stay on two lines; prose wraps in full so
                    // large text never cuts an instruction short.
                    maxLines: summaryIsMachineText ? 2 : null,
                    overflow: summaryIsMachineText
                        ? TextOverflow.ellipsis
                        : null,
                  ),
                  if (child case final child?) ...[
                    const SizedBox(height: 8),
                    child,
                  ],
                  const SizedBox(height: 12),
                  Align(
                    alignment: AlignmentDirectional.centerEnd,
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(
                        maxWidth: _maxActionsWidth,
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: _actionRows(context),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Bottom panel showing a running batch with a cancel button.
class SftpBatchProgressBar extends StatelessWidget {
  /// Creates the bar for [progress].
  const SftpBatchProgressBar({required this.progress, super.key});

  /// Progress to show.
  final SftpBatchProgress progress;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: progress,
    builder: (context, _) {
      final position = (progress.index + 1).clamp(1, progress.total);
      final title = !progress.cancelRequested
          ? progress.total == 1
                ? progress.verb.toLowerCase()
                : '${progress.verb.toLowerCase()} $position of ${progress.total}'
          : progress.currentItemFinishes
          ? progress.finishingCount > 1
                ? 'cancelling after these files'
                : 'cancelling after this file'
          : 'cancelling';
      return SftpBottomPanel(
        title: title,
        titleIsLive: true,
        summary: progress.runningCount > 1
            ? '${progress.currentName} and ${progress.runningCount - 1} more'
            : progress.currentName ?? '',
        summaryIsMachineText: true,
        actions: [
          if (progress.cancellable)
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                minimumSize: const Size.fromHeight(48),
              ),
              onPressed: progress.cancelRequested ? null : progress.cancel,
              icon: const Icon(Icons.close),
              label: Text(progress.cancelRequested ? 'Cancelling…' : 'Cancel'),
            ),
        ],
        // An indeterminate bar animates forever, so reduced motion drops it
        // and the title alone reports the work.
        child: progress.indeterminate && MediaQuery.disableAnimationsOf(context)
            ? null
            : LinearProgressIndicator(
                value: progress.indeterminate ? null : progress.fraction,
                semanticsLabel: progress.indeterminate
                    ? progress.verb
                    : '${progress.verb} $position of ${progress.total}',
              ),
      );
    },
  );
}

/// Bottom panel for batch actions on the selected files.
class SftpBatchSelectionBar extends StatelessWidget {
  /// Creates the bar.
  const SftpBatchSelectionBar({
    required this.selectedCount,
    required this.onDone,
    required this.onDownload,
    required this.onMove,
    required this.onDelete,
    super.key,
  });

  /// Number of selected files.
  final int selectedCount;

  /// Leaves selection mode.
  final VoidCallback onDone;

  /// Downloads the selection.
  final VoidCallback onDownload;

  /// Starts moving the selection.
  final VoidCallback onMove;

  /// Deletes the selection.
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final hasSelection = selectedCount > 0;
    final colorScheme = Theme.of(context).colorScheme;
    const size = Size.fromHeight(48);
    Widget action(
      IconData icon,
      String label,
      VoidCallback onPressed, {
      Color? color,
    }) => TextButton(
      style: TextButton.styleFrom(
        minimumSize: size,
        foregroundColor: color ?? colorScheme.onSurface,
        padding: const EdgeInsets.symmetric(horizontal: 4),
      ),
      onPressed: hasSelection ? onPressed : null,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [Icon(icon), Text(label, maxLines: 1)],
      ),
    );
    return SftpBottomPanel(
      title: hasSelection
          ? '$selectedCount ${selectedCount == 1 ? 'file' : 'files'} selected'
          : 'select files',
      summary: hasSelection
          ? 'Selections stay as you open other folders.'
          : 'Tap files to select them. Folders still open.',
      actions: [
        action(Icons.download, 'Download', onDownload),
        action(Icons.drive_file_move_outline, 'Move', onMove),
        action(
          Icons.delete_outline,
          'Delete',
          onDelete,
          color: colorScheme.error,
        ),
        TextButton(
          style: TextButton.styleFrom(
            minimumSize: size,
            foregroundColor: colorScheme.onSurface,
            padding: const EdgeInsets.symmetric(horizontal: 4),
          ),
          onPressed: onDone,
          child: const Column(
            mainAxisSize: MainAxisSize.min,
            children: [Icon(Icons.check), Text('Done', maxLines: 1)],
          ),
        ),
      ],
    );
  }
}

/// Bottom panel shown while choosing where to move files.
class SftpMoveBar extends StatelessWidget {
  /// Creates the bar.
  const SftpMoveBar({
    required this.fileNames,
    required this.onCancel,
    required this.onMoveHere,
    super.key,
  });

  /// Names of the files being moved, which the list no longer marks once
  /// another folder is open.
  final List<String> fileNames;

  /// Abandons the move.
  final VoidCallback onCancel;

  /// Moves the files into the open folder.
  final VoidCallback onMoveHere;

  @override
  Widget build(BuildContext context) {
    const size = Size.fromHeight(48);
    final theme = Theme.of(context);
    final count = fileNames.length;
    return SftpBottomPanel(
      title: 'move $count ${count == 1 ? 'file' : 'files'}',
      summary: describeSftpFileNames(fileNames),
      summaryIsMachineText: true,
      actions: [
        OutlinedButton.icon(
          style: OutlinedButton.styleFrom(minimumSize: size),
          onPressed: onCancel,
          icon: const Icon(Icons.close),
          label: const Text('Cancel'),
        ),
        FilledButton.icon(
          style: FilledButton.styleFrom(minimumSize: size),
          onPressed: onMoveHere,
          icon: const Icon(Icons.drive_file_move_outline),
          label: const Text('Move here'),
        ),
      ],
      child: Text(
        'Open the destination folder, then tap Move here.',
        style: theme.textTheme.bodyMedium?.copyWith(
          color: theme.colorScheme.onSurfaceVariant,
        ),
      ),
    );
  }
}

/// The first few of [names], then how many more there are:
/// `a.txt, b.txt, c.txt and 2 more`.
String describeSftpFileNames(List<String> names, {int shown = 3}) {
  if (names.length <= shown) return names.join(', ');
  return '${names.take(shown).join(', ')} and ${names.length - shown} more';
}
