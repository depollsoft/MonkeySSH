import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math';

import 'package:dartssh2/dartssh2.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as path;

import '../../app/theme.dart';
import '../../domain/services/remote_file_service.dart';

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
  });

  /// Per-item results in the order the items were given.
  final List<SftpBatchItemResult> results;

  /// The first failure, used for telemetry categories and diagnostics.
  final Object? firstError;

  /// Whether the user cancelled the batch.
  final bool cancelled;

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
  const SftpBatchItemFailure(this.detail);

  /// Short, path-free reason shown for the item.
  final String detail;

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

/// Thrown from a batch step that must not run beside other items. The batch
/// lets the running items end, then runs this one again with nothing beside
/// it.
class SftpBatchRunAloneException implements Exception {
  /// Creates the exception.
  const SftpBatchRunAloneException();

  @override
  String toString() => 'Must run alone';
}

/// One started item of a [SftpBatchProgress].
class _SftpBatchActiveItem {
  _SftpBatchActiveItem(this.name, this.totalBytes);

  final String name;
  final int? totalBytes;
  int bytes = 0;
  bool finishes = false;

  double get fraction => switch (totalBytes) {
    final total? when total > 0 => (bytes / total).clamp(0.0, 1.0),
    _ => 0,
  };
}

/// Live state of a running batch for [SftpBatchProgressBar].
///
/// Several items can be in progress at once; each is known by its index.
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
  final _active = SplayTreeMap<int, _SftpBatchActiveItem>();
  int _endedCount = 0;
  double _fraction = 0;
  String? _currentName;
  bool _cancelRequested = false;

  /// Number of items that ended, whatever their result.
  int get endedCount => _endedCount;

  /// The item in progress that comes first in the batch or, after Cancel, the
  /// first one that still runs to its end.
  String? get currentName => _currentName;

  /// Whether the user asked to stop.
  bool get cancelRequested => _cancelRequested;

  /// Number of items in progress that run to their end after Cancel.
  int get finishingCount =>
      _active.values.where((item) => item.finishes).length;

  /// Overall completion between 0 and 1, counting bytes of the items in
  /// progress when their size is known. It never goes down, also when an item
  /// starts over.
  double get fraction => total == 0 ? 1 : _fraction;

  void _changed() {
    if (total > 0) {
      final partial = _active.values.fold<double>(
        0,
        (sum, item) => sum + item.fraction,
      );
      _fraction = max(
        _fraction,
        ((_endedCount + partial) / total).clamp(0.0, 1.0),
      );
    }
    final shown = _cancelRequested
        ? _active.values.where((item) => item.finishes).firstOrNull ??
              _active.values.firstOrNull
        : _active.values.firstOrNull;
    if (shown != null) _currentName = shown.name;
    notifyListeners();
  }

  /// Marks item [index] named [name] as started.
  void start(int index, String name, {int? totalBytes}) {
    _active[index] = _SftpBatchActiveItem(name, totalBytes);
    _changed();
  }

  /// Marks item [index] as ended, or with [again] as waiting to start over.
  void end(int index, {bool again = false}) {
    _active.remove(index);
    if (!again) _endedCount++;
    _changed();
  }

  /// Marks item [index] as one that Cancel must not interrupt, such as an
  /// upload writing over a file that already existed.
  void finishAfterCancel(int index) {
    _active[index]?.finishes = true;
    _changed();
  }

  /// Records bytes moved for item [index].
  void updateBytes(int index, int bytes) {
    _active[index]?.bytes = bytes;
    _changed();
  }

  /// Requests cancellation and runs registered cancel callbacks.
  void cancel() {
    if (_cancelRequested) return;
    _cancelRequested = true;
    for (final listener in List.of(_cancelListeners)) {
      listener();
    }
    _changed();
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

/// Most files a batch works on at once over one SFTP session.
const sftpBatchMaxConcurrentFiles = 16;

/// Runs [run] for each item and records per-item results in item order.
///
/// Items start in order, up to [maxConcurrent] at once. With [sizeOf], an item
/// starts beside others only while their sizes add up to at most
/// [maxBytesInFlight], so a large file, or one of unknown size, has the
/// connection to itself, as does one that [mustRunAlone]. Items with the same
/// [targetOf] run one after the other.
///
/// A server may refuse an item only because others are in progress, for
/// example when it runs out of file handles. With [retryRefused], an item that
/// fails that way is run once more with nothing beside it, and if that works,
/// fewer items run at once from then on. [run] must then check that the other
/// try still means the same.
///
/// After a cancellation nothing starts any more, and every item that did not
/// complete is skipped. With [stopOnFailure], the first item runs alone until
/// one succeeds, and the first failure skips the items not yet started.
Future<SftpBatchReport> runSftpBatch<T>({
  required List<T> items,
  required String Function(T item) nameOf,
  required Future<void> Function(T item, int index) run,
  required SftpBatchProgress progress,
  bool stopOnFailure = false,
  String stoppedDetail = 'Not attempted',
  int maxConcurrent = 1,
  int maxBytesInFlight = 0,
  int? Function(T item)? sizeOf,
  bool Function(T item)? mustRunAlone,
  Object Function(T item)? targetOf,
  bool retryRefused = false,
}) async {
  if (items.isEmpty) return const SftpBatchReport([]);
  final results = List<SftpBatchItemResult?>.filled(items.length, null);
  final running = <int, _SftpBatchRun>{};
  // Items to run again alone.
  final again = SplayTreeSet<int>();
  // What the server refused those items with, and the limit at that time.
  final refusals = <int, ({SftpStatusError error, int limit})>{};
  final finished = Completer<void>();
  Object? firstError;
  // Why the items without a result were not run, once nothing may start.
  String? stopDetail;
  var cancelled = false;
  var anyDone = false;
  var next = 0;
  var limit = maxConcurrent;

  bool mayStart(_SftpBatchRun candidate) {
    if (running.isEmpty) return true;
    if (running.length >= limit || (stopOnFailure && !anyDone)) return false;
    if (candidate.alone || running.values.any((other) => other.alone)) {
      return false;
    }
    var bytes = candidate.bytes;
    for (final other in running.values) {
      if (candidate.target != null && candidate.target == other.target) {
        return false;
      }
      bytes += other.bytes;
    }
    return bytes <= maxBytesInFlight;
  }

  late final void Function() startItems;

  Future<void> runItem(int index, _SftpBatchRun current) async {
    final item = items[index];
    final name = nameOf(item);
    var runAgain = false;
    void end(SftpBatchOutcome outcome, [String? detail]) =>
        results[index] = SftpBatchItemResult(name, outcome, detail: detail);
    try {
      await run(item, index);
      end(SftpBatchOutcome.done);
      anyDone = true;
      // It works alone, so it was refused for running beside others.
      if (refusals[index]?.limit == limit) limit = max(1, limit ~/ 2);
    } on SftpBatchItemSkipped catch (skip) {
      end(SftpBatchOutcome.skipped, skip.detail);
    } on Object catch (error) {
      if (isSftpBatchCancellation(error) ||
          (progress.cancelRequested && error is! SftpBatchItemFailure)) {
        cancelled = true;
        stopDetail ??= 'Cancelled';
        end(SftpBatchOutcome.skipped, 'Cancelled');
      } else if (error is SftpBatchRunAloneException) {
        runAgain = true;
        again.add(index);
      } else if (retryRefused &&
          current.shared &&
          error is SftpStatusError &&
          error.code == SftpStatusCode.failure) {
        runAgain = true;
        again.add(index);
        refusals[index] = (error: error, limit: current.limit);
      } else {
        firstError ??= error;
        end(SftpBatchOutcome.failed, describeSftpBatchError(error));
        if (progress.cancelRequested) {
          cancelled = true;
          stopDetail ??= 'Cancelled';
        } else if (stopOnFailure) {
          stopDetail ??= stoppedDetail;
        }
      }
    }
    running.remove(index);
    progress.end(index, again: runAgain);
    startItems();
  }

  void start(int index, _SftpBatchRun current) {
    if (running.isNotEmpty) {
      current.shared = true;
      for (final other in running.values) {
        other.shared = true;
      }
    }
    running[index] = current;
    progress.start(index, nameOf(items[index]), totalBytes: current.size);
    unawaited(runItem(index, current));
  }

  startItems = () {
    while (again.isNotEmpty || next < items.length) {
      if (stopDetail == null && progress.cancelRequested) {
        cancelled = true;
        stopDetail = 'Cancelled';
      }
      if (stopDetail != null) break;
      final runsAgain = again.isNotEmpty;
      final index = runsAgain ? again.first : next;
      final size = sizeOf?.call(items[index]);
      final candidate = _SftpBatchRun(
        size: size,
        bytes: sizeOf == null ? 0 : size ?? maxBytesInFlight + 1,
        target: targetOf?.call(items[index]),
        limit: limit,
        alone: runsAgain || (mustRunAlone?.call(items[index]) ?? false),
      );
      if (!mayStart(candidate)) return;
      if (runsAgain) {
        again.remove(index);
      } else {
        next++;
      }
      start(index, candidate);
    }
    if (running.isEmpty && !finished.isCompleted) finished.complete();
  };
  startItems();
  await finished.future;
  // The other try never came, so the refusal is what happened.
  for (final index in again) {
    if (refusals[index]?.error case final error?) {
      firstError ??= error;
      results[index] = SftpBatchItemResult(
        nameOf(items[index]),
        SftpBatchOutcome.failed,
        detail: describeSftpBatchError(error),
      );
    }
  }
  return SftpBatchReport(
    [
      for (final (index, result) in results.indexed)
        if (result != null)
          result
        else
          SftpBatchItemResult(
            nameOf(items[index]),
            SftpBatchOutcome.skipped,
            detail: stopDetail,
          ),
    ],
    firstError: firstError,
    cancelled: cancelled,
  );
}

/// One item that [runSftpBatch] is running.
class _SftpBatchRun {
  _SftpBatchRun({
    required this.size,
    required this.bytes,
    required this.target,
    required this.limit,
    required this.alone,
  });

  final int? size;

  /// Bytes to count against the limit; more than the limit when unknown.
  final int bytes;
  final Object? target;

  /// Most items allowed at once when this one started.
  final int limit;

  /// Whether nothing may run beside this item.
  final bool alone;

  /// Whether another item was in progress at any point of this run.
  bool shared = false;
}

/// Characters that a file system which ignores how accents are encoded can
/// store in more than one way: combining marks, Hangul parts, and characters
/// that only exist as an alias of others.
final _aliasedCharacter = RegExp(
  r'[\p{M}\u0374\u0387\u1100-\u11FF\u1F00-\u1FFF\u2000\u2001\u2126\u212B'
  r'\u2329\u232A\uF900-\uFAFF\u{2F800}-\u{2FA1F}]',
  unicode: true,
);
final _nonAscii = RegExp(r'[^\x00-\x7F]');

/// Keys that are equal for [names] that may be one file on some server.
///
/// macOS and Windows servers ignore case, Windows also trailing dots and
/// spaces, and macOS how accents are encoded. Names that are not plain ASCII
/// all get one key when the batch holds such an encoding, which can only cost
/// speed.
List<String> sftpUploadTargetKeys(List<String> names) {
  final folded = [
    for (final name in names)
      name
          // The aliases of ASCII characters.
          .replaceAll('\u037E', ';')
          .replaceAll('\u1FEF', '`')
          .toUpperCase()
          .toLowerCase()
          .replaceAll('\u00DF', 'ss')
          .replaceAll(RegExp(r'[. ]+$'), ''),
  ];
  if (!names.any(_aliasedCharacter.hasMatch)) return folded;
  return [
    for (final name in folded)
      if (_nonAscii.hasMatch(name)) '\u0000' else name,
  ];
}

/// Whether [before] and [after], from two looks at one path, show the same
/// unchanged entry, or both show none.
bool isSameSftpEntry(SftpFileAttrs? before, SftpFileAttrs? after) =>
    before?.mode?.value == after?.mode?.value &&
    before?.size == after?.size &&
    before?.modifyTime == after?.modifyTime &&
    before?.userID == after?.userID &&
    before?.groupID == after?.groupID &&
    (before == null) == (after == null);

/// Whether [error] reports a user cancellation.
bool isSftpBatchCancellation(Object error) =>
    error is SftpBatchCancelledException ||
    error is RemoteFileDownloadCancelledException;

/// Short, path-free reason for a failed batch item.
String describeSftpBatchError(Object error) => switch (error) {
  SftpBatchItemFailure(:final detail) => detail,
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
      // Several files can be in progress, so this counts the ones that ended.
      final position = min(progress.endedCount + 1, progress.total);
      final title = !progress.cancelRequested
          ? progress.total == 1
                ? progress.verb.toLowerCase()
                : '${progress.verb.toLowerCase()} $position of ${progress.total}'
          : switch (progress.finishingCount) {
              0 => 'cancelling',
              1 => 'cancelling after this file',
              final count => 'cancelling after $count files',
            };
      return SftpBottomPanel(
        title: title,
        titleIsLive: true,
        summary: progress.currentName ?? '',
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
