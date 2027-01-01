// ignore_for_file: public_member_api_docs

import 'dart:async';

import 'package:monkeyssh/domain/models/git_working_tree.dart';
import 'package:monkeyssh/domain/services/git_working_tree_service.dart';

/// Serves canned snapshots and diffs, recording what the sheet asked for.
class FakeGitWorkingTreeService extends GitWorkingTreeService {
  FakeGitWorkingTreeService({
    required this.snapshots,
    this.diffs = const {},
    this.untrackedCounts = const {},
  }) : super(
         (command, {required maxBytes, required timeout}) =>
             throw UnimplementedError(),
       );

  /// Returned in order by [loadStatus]; the last one repeats.
  final List<Object> snapshots;
  final Map<String, Object> diffs;
  final Map<String, GitLineCounts> untrackedCounts;
  final statusDirectories = <String>[];
  final statusBaseRefs = <String?>[];
  final diffRequests = <String>[];
  final diffBaseCommits = <String?>[];
  Completer<void>? untrackedGate;

  /// When set, [loadDiff] waits for it before answering.
  Completer<void>? diffGate;

  @override
  Future<GitWorkingTreeSnapshot> loadStatus(
    String directory, {
    String? baseRef,
  }) async {
    statusDirectories.add(directory);
    statusBaseRefs.add(baseRef);
    final index = (statusDirectories.length - 1).clamp(0, snapshots.length - 1);
    final next = snapshots[index];
    if (next is GitWorkingTreeSnapshot) {
      return next;
    }
    if (next is Exception) {
      throw next;
    }
    throw StateError('unexpected snapshot $next');
  }

  /// The files in [snapshots] already carry their counts.
  @override
  Future<Map<String, GitLineCounts>> loadTrackedCounts(
    GitWorkingTreeSnapshot snapshot,
    List<GitChangedFile> files,
  ) async => const {};

  @override
  Future<Map<String, GitLineCounts>> loadUntrackedCounts(
    String repositoryRoot,
    List<String> paths,
  ) async {
    await untrackedGate?.future;
    return untrackedCounts;
  }

  @override
  Future<GitFileDiff> loadDiff(
    String repositoryRoot,
    GitChangedFile file, {
    String? baseCommit,
  }) async {
    diffRequests.add('${file.group.name}:${file.path}');
    diffBaseCommits.add(baseCommit);
    await diffGate?.future;
    final diff = diffs[file.path];
    if (diff is GitFileDiff) {
      return diff;
    }
    if (diff is Exception) {
      throw diff;
    }
    throw StateError('no diff');
  }
}
