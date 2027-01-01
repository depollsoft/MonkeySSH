/// Granular ACP permission policies and fail-closed workspace edit evaluation.
///
/// Paths inspected here come from provider tool calls and are never logged or
/// sent to telemetry.
library;

import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart';

import 'acp_updates.dart';

/// Maximum distinct candidate file paths extracted for one tool call before
/// failing closed (`null` = unknown).
const int kAcpMaxChangedPaths = 256;

/// Maximum distinct tool calls tracked per session in [AcpToolCallPathTracker].
const int kAcpMaxTrackedToolCalls = 512;

/// Maximum evicted tool-call IDs remembered per session before falling back to
/// session-wide unknown status for untracked IDs.
const int kAcpMaxEvictedToolCallIds = 1024;

/// Maximum distinct sessions tracked concurrently in [AcpToolCallPathTracker].
const int kAcpMaxTrackedSessions = 64;

/// Maximum evicted session IDs remembered before oldest evicted session IDs
/// expire.
const int kAcpMaxEvictedSessions = 256;

/// Prefix identifying Antigravity `interaction_*` user-input permission
/// requests, which must never be auto-approved.
const String kAcpInteractionToolCallPrefix = 'interaction_';

/// Client-side permission policy for an ACP session.
enum AcpPermissionPolicy {
  /// Restrict the session to read-only operations: deny non-read permission
  /// requests, block file writes and terminal creation, and never auto-approve
  /// mutations or commands.
  readOnly,

  /// Prompt the user for every permission request and file write.
  ask,

  /// Auto-approve workspace-contained file mutations (`edit`, `delete`, `move`
  /// with checkable paths canonicalizing inside allowed roots, and validated
  /// `fs/write_text_file` writes). Prompt for everything else.
  autoAcceptEdits,

  /// Auto-approve supported permission requests (except `interaction_*`
  /// user-input questions) and validated `fs/write_text_file` writes inside
  /// allowed roots.
  yolo,
}

/// Accumulated tool-call metadata tracked across `tool_call` and
/// `tool_call_update` notifications for fail-closed permission evaluation.
@immutable
final class AcpTrackedToolCallState {
  /// Creates tracked tool-call state.
  AcpTrackedToolCallState({
    this.toolKind,
    List<String> changedPaths = const <String>[],
    this.pathsUnknown = false,
    this.hasNonReadKind = false,
    this.hasMutationContent = false,
  }) : changedPaths = List<String>.unmodifiable(changedPaths);

  /// Most recently observed tool kind, if any.
  final AcpToolKind? toolKind;

  /// Accumulated checkable candidate paths (deduplicated, bounded by
  /// [kAcpMaxChangedPaths]).
  final List<String> changedPaths;

  /// Whether any observed update for this tool call carried unknown or
  /// uncheckable path metadata (sticky fail-closed flag).
  final bool pathsUnknown;

  /// Whether any observed update for this tool call carried a non-read tool
  /// kind (sticky fail-closed flag for [AcpPermissionPolicy.readOnly]).
  final bool hasNonReadKind;

  /// Whether any observed update or content chunk for this tool call carried a
  /// diff or unclassifiable content entry (sticky fail-closed flag for
  /// [AcpPermissionPolicy.readOnly]).
  final bool hasMutationContent;
}

/// Decision produced by [AcpPermissionPolicyEvaluator].
@immutable
final class AcpPermissionPolicyDecision {
  /// Prompt the user instead of auto-approving or denying.
  const AcpPermissionPolicyDecision.ask()
    : autoApprove = false,
      autoDeny = false,
      selectedOption = null;

  /// Auto-approve by selecting [option].
  const AcpPermissionPolicyDecision.allow(AcpPermissionOption option)
    : autoApprove = true,
      autoDeny = false,
      selectedOption = option;

  /// Automatically deny, selecting [option] (`reject_once`) when available or
  /// cancelling when no `reject_once` option is offered.
  const AcpPermissionPolicyDecision.deny([this.selectedOption])
    : autoApprove = false,
      autoDeny = true;

  /// Whether the request should be auto-approved without prompting the user.
  final bool autoApprove;

  /// Whether the request should be automatically denied without prompting.
  final bool autoDeny;

  /// The agent-provided permission option to select when [autoApprove] or
  /// [autoDeny] selects an explicit option.
  final AcpPermissionOption? selectedOption;
}

/// Callback that verifies a single candidate path canonicalizes strictly
/// inside the session's allowed workspace roots (including symlink and
/// dangling-symlink checks).
typedef AcpWorkspacePathContainmentChecker = Future<bool> Function(
  String candidatePath,
);

/// Whether [toolCallId] names an `interaction_*` user-input question rather
/// than a tool approval.
bool isAcpInteractionToolCallId(String toolCallId) =>
    toolCallId.startsWith(kAcpInteractionToolCallPrefix);

/// Whether [request] is an `interaction_*` user-input permission request.
///
/// Interaction requests ask the user to choose among agent-presented answers
/// and must never be auto-approved, even under [AcpPermissionPolicy.yolo].
bool isAcpInteractionPermissionRequest(AcpPermissionRequest request) {
  final id = request.toolCall.toolCallId;
  if (!isAcpInteractionToolCallId(id)) return false;
  if (request.options.isEmpty) return false;
  final seen = <String>{};
  for (final option in request.options) {
    if (option.id.isEmpty || !seen.add(option.id)) return false;
  }
  return true;
}

/// Fail-closed evaluator for [AcpPermissionPolicy] decisions.
abstract final class AcpPermissionPolicyEvaluator {
  static final _uriSchemePattern = RegExp('^[A-Za-z][A-Za-z0-9+.-]*:');
  static final _windowsDrivePathPattern = RegExp(r'^[A-Za-z]:[\\/]');

  // Antigravity uses a capital P. Check it even when locations also exist.
  static const _rawInputPathKeys = <String>[
    'path',
    'Path',
    'filePath',
    'file_path',
  ];
  static const _v2SinglePathOperations = <String>{
    'add',
    'delete',
    'modify',
    'copy',
  };

  /// Whether [kind] is a read-only tool kind (`read`, `search`, `think`).
  static bool isReadKind(AcpToolKind? kind) =>
      kind == AcpToolKind.read ||
      kind == AcpToolKind.search ||
      kind == AcpToolKind.think;

  /// Whether [kind] is a workspace file-mutation tool kind (`edit`, `delete`,
  /// `move`).
  ///
  /// Everything else (`execute`, `fetch`, `other`, `switch_mode`, `read`,
  /// `search`, `think`, or `null`) never qualifies as a workspace edit.
  static bool isMutationKind(AcpToolKind? kind) =>
      kind == AcpToolKind.edit ||
      kind == AcpToolKind.delete ||
      kind == AcpToolKind.move;

  /// Validates [raw] as a literal checkable path string, or returns `null` if
  /// uncheckable (fail-closed).
  ///
  /// Preserves literal path semantics without trimming: rejects non-strings,
  /// empty/blank strings, leading or trailing whitespace, NUL bytes, POSIX
  /// paths containing backslashes (both absolute and relative), and relative
  /// paths starting with `~` or carrying a URI scheme.
  static String? checkablePath(Object? raw, {bool isPosix = true}) {
    if (raw is! String) return null;
    if (raw.isEmpty || raw.contains('\u0000')) return null;
    if (raw != raw.trim()) return null;
    if (isPosix && raw.contains(r'\')) return null;

    // Absolute POSIX path or Windows drive/UNC path.
    if (raw.startsWith('/')) return raw;
    if (!isPosix &&
        (_windowsDrivePathPattern.hasMatch(raw) || raw.startsWith(r'\\'))) {
      return raw;
    }

    // Relative path checks: reject tilde expansion and URI schemes.
    if (raw.startsWith('~')) return null;
    if (_uriSchemePattern.hasMatch(raw)) return null;
    return raw;
  }

  /// Extracts candidate mutated paths from [toolCall], merged with any prior
  /// [trackedPaths] accumulated across earlier updates for the same tool call.
  ///
  /// Returns `null` when paths are unknown or uncheckable (fail-closed):
  /// - [trackedUnknown] is true
  /// - any location carries an uncheckable path
  /// - any content entry is an unknown content type (only `content`,
  ///   `terminal`, and valid `diff` entries are accepted)
  /// - a v1 diff omits a checkable `path`, or a v2 diff carries an unknown
  ///   `operation`, missing `oldPath`/`path` on `move`, missing `path` on
  ///   `add`/`delete`/`modify`/`copy`, or a patch-only diff without a checkable
  ///   path
  /// - `rawInput` carries a non-nullish `path`/`Path`/`filePath`/`file_path` that is
  ///   not a checkable string, or the aliases disagree
  /// - total distinct paths exceed [kAcpMaxChangedPaths] (256)
  static List<String>? extractChangedPaths(
    AcpToolCallUpdate toolCall, {
    List<String>? trackedPaths,
    bool trackedUnknown = false,
    AcpToolKind? trackedKind,
    bool isPosix = true,
  }) {
    // Keep trackedKind accepted in signature for symmetry with callers;
    // path extraction itself is kind-agnostic and always fail-closed.
    final _ = trackedKind;
    if (trackedUnknown) return null;

    final result = <String>[];
    final seen = <String>{};

    bool addPath(Object? raw) {
      final checked = checkablePath(raw, isPosix: isPosix);
      if (checked == null) return false;
      if (seen.add(checked)) {
        if (result.length >= kAcpMaxChangedPaths) return false;
        result.add(checked);
      }
      return true;
    }

    if (trackedPaths != null) {
      for (final existing in trackedPaths) {
        if (!addPath(existing)) return null;
      }
    }

    // 1. locations[]
    final locations = toolCall.locations;
    if (locations != null) {
      for (final location in locations) {
        if (!addPath(location.path)) return null;
      }
    }

    // 2. content[]
    final content = toolCall.content;
    if (content != null) {
      for (final item in content) {
        if (!_extractToolContentItemPaths(item, addPath)) return null;
      }
    }

    // 3. rawInput path keys
    final rawInput = toolCall.rawInput;
    if (rawInput is Map) {
      String? rawPath;
      for (final key in _rawInputPathKeys) {
        if (!rawInput.containsKey(key)) continue;
        final value = rawInput[key];
        if (value == null) continue;
        if (value is! String || (rawPath != null && value != rawPath)) {
          return null;
        }
        rawPath = value;
      }
      if (rawPath != null && !addPath(rawPath)) return null;
    }

    return List<String>.unmodifiable(result);
  }

  /// Extracts candidate mutated paths from one incremental
  /// `tool_call_content_chunk` [item], merged with any prior [trackedPaths].
  ///
  /// Returns `null` when [trackedUnknown] is true, [item] cannot be classified,
  /// any diff path is uncheckable, or distinct paths exceed
  /// [kAcpMaxChangedPaths].
  static List<String>? extractChangedPathsFromContentItem(
    AcpToolContent item, {
    List<String>? trackedPaths,
    bool trackedUnknown = false,
    bool isPosix = true,
  }) {
    if (trackedUnknown) return null;

    final result = <String>[];
    final seen = <String>{};

    bool addPath(Object? raw) {
      final checked = checkablePath(raw, isPosix: isPosix);
      if (checked == null) return false;
      if (seen.add(checked)) {
        if (result.length >= kAcpMaxChangedPaths) return false;
        result.add(checked);
      }
      return true;
    }

    if (trackedPaths != null) {
      for (final existing in trackedPaths) {
        if (!addPath(existing)) return null;
      }
    }

    if (!_extractToolContentItemPaths(item, addPath)) return null;
    return List<String>.unmodifiable(result);
  }

  static bool _extractToolContentItemPaths(
    AcpToolContent item,
    bool Function(Object? raw) addPath,
  ) {
    switch (item) {
      case AcpToolContentBlock() || AcpToolTerminal():
        return true;
      case AcpToolDiff():
        if (item.changes.isEmpty) {
          // v1 diff (or v2 patch-only diff without structured changes):
          // require a checkable path.
          return addPath(item.path);
        }
        // v2 diff with structured changes[].
        if (item.path.isNotEmpty && !addPath(item.path)) return false;
        for (final change in item.changes) {
          if (change.operation == 'move') {
            if (!addPath(change.oldPath) || !addPath(change.path)) {
              return false;
            }
          } else if (_v2SinglePathOperations.contains(change.operation)) {
            if (!addPath(change.path)) return false;
          } else {
            return false;
          }
        }
        return true;
      case AcpToolSessionReference() || AcpUnknownToolContent():
        return false;
    }
  }

  /// Selects an auto-approve option (`allow_once` ONLY).
  ///
  /// Never falls back to `allow_always`, because persistent provider-side
  /// grants can outlive the user's policy or authorize later out-of-workspace
  /// mutations without prompting.
  static AcpPermissionOption? selectAutoApproveOption(
    List<AcpPermissionOption> options,
  ) => options
      .where((option) => option.kind == AcpPermissionOptionKind.allowOnce)
      .firstOrNull;

  /// Selects a one-shot reject option (`reject_once` ONLY) for automatic
  /// read-only denials. Never picks `reject_always`.
  static AcpPermissionOption? selectRejectOption(
    List<AcpPermissionOption> options,
  ) => options
      .where((option) => option.kind == AcpPermissionOptionKind.rejectOnce)
      .firstOrNull;

  /// Whether [content] carries a diff or unclassifiable entry that fails
  /// closed under [AcpPermissionPolicy.readOnly].
  static bool contentHasMutation(Iterable<AcpToolContent>? content) {
    if (content == null) return false;
    for (final item in content) {
      if (item is! AcpToolContentBlock && item is! AcpToolTerminal) {
        return true;
      }
    }
    return false;
  }

  /// Evaluates whether `fs/write_text_file` should auto-approve once its path
  /// has ALREADY been verified inside canonical allowed roots.
  static bool shouldAutoApproveValidatedWrite(AcpPermissionPolicy policy) =>
      policy == AcpPermissionPolicy.autoAcceptEdits ||
      policy == AcpPermissionPolicy.yolo;

  /// Synchronously evaluates a `session/request_permission` request under
  /// [AcpPermissionPolicy.readOnly], failing closed on non-read kinds,
  /// command/other subjects, ambiguous/conflicting v1/v2 shapes, and mutation
  /// content while leaving clean `interaction_*` questions and verified
  /// read-only requests for the user.
  static AcpPermissionPolicyDecision evaluateReadOnlyPermissionRequest({
    required AcpPermissionRequest request,
    AcpTrackedToolCallState? tracked,
  }) {
    if (request.hasAmbiguousOrUnsafeShape ||
        request.subject is AcpCommandPermissionSubject ||
        request.subject is AcpOtherPermissionSubject) {
      return AcpPermissionPolicyDecision.deny(
        selectRejectOption(request.options),
      );
    }
    final requestKind = request.toolCall.toolKind;
    final trackedKind = tracked?.toolKind;
    final hasNonRead =
        (requestKind != null && !isReadKind(requestKind)) ||
        (trackedKind != null && !isReadKind(trackedKind)) ||
        (tracked?.hasNonReadKind ?? false);
    final hasMutation =
        contentHasMutation(request.toolCall.content) ||
        (tracked?.hasMutationContent ?? false);
    if (hasNonRead || hasMutation) {
      return AcpPermissionPolicyDecision.deny(
        selectRejectOption(request.options),
      );
    }
    if (isAcpInteractionToolCallId(request.toolCall.toolCallId)) {
      return const AcpPermissionPolicyDecision.ask();
    }
    final resolvedKind = requestKind ?? trackedKind;
    if (isReadKind(resolvedKind)) {
      return const AcpPermissionPolicyDecision.ask();
    }
    return AcpPermissionPolicyDecision.deny(
      selectRejectOption(request.options),
    );
  }

  /// Evaluates a `session/request_permission` request under [policy].
  ///
  /// [isPathWithinWorkspace] MUST canonicalize each path (resolving symlinks
  /// and failing closed on traversal or dangling symlinks) and check
  /// containment against every allowed root set for the session.
  static Future<AcpPermissionPolicyDecision> evaluatePermissionRequest({
    required AcpPermissionPolicy policy,
    required AcpPermissionRequest request,
    required AcpWorkspacePathContainmentChecker isPathWithinWorkspace,
    AcpTrackedToolCallState? tracked,
    bool isPosix = true,
  }) async {
    if (policy == AcpPermissionPolicy.ask) {
      return const AcpPermissionPolicyDecision.ask();
    }

    if (policy == AcpPermissionPolicy.readOnly) {
      return evaluateReadOnlyPermissionRequest(
        request: request,
        tracked: tracked,
      );
    }

    // Never auto-approve `interaction_*` user-input questions.
    if (isAcpInteractionToolCallId(request.toolCall.toolCallId)) {
      return const AcpPermissionPolicyDecision.ask();
    }

    final option = selectAutoApproveOption(request.options);
    if (option == null) {
      return const AcpPermissionPolicyDecision.ask();
    }

    if (policy == AcpPermissionPolicy.yolo) {
      return AcpPermissionPolicyDecision.allow(option);
    }

    // AcpPermissionPolicy.autoAcceptEdits:
    // Ambiguous shapes and command subjects never qualify as workspace edits.
    if (request.hasAmbiguousOrUnsafeShape ||
        request.subject is AcpCommandPermissionSubject ||
        request.subject is AcpOtherPermissionSubject) {
      return const AcpPermissionPolicyDecision.ask();
    }

    final resolvedKind = request.toolCall.toolKind ?? tracked?.toolKind;
    if (!isMutationKind(resolvedKind)) {
      return const AcpPermissionPolicyDecision.ask();
    }

    final changedPaths = extractChangedPaths(
      request.toolCall,
      trackedPaths: tracked?.changedPaths,
      trackedUnknown: tracked?.pathsUnknown ?? false,
      trackedKind: tracked?.toolKind,
      isPosix: isPosix,
    );
    if (changedPaths == null || changedPaths.isEmpty) {
      return const AcpPermissionPolicyDecision.ask();
    }

    for (final candidate in changedPaths) {
      try {
        final withinWorkspace = await isPathWithinWorkspace(candidate);
        if (!withinWorkspace) {
          return const AcpPermissionPolicyDecision.ask();
        }
      } on Object {
        return const AcpPermissionPolicyDecision.ask();
      }
    }

    return AcpPermissionPolicyDecision.allow(option);
  }
}

final class _TrackedToolCallRecord {
  const _TrackedToolCallRecord(this.state, this.revision);

  final AcpTrackedToolCallState state;
  final int revision;
}

final class _TrackedSessionCalls {
  _TrackedSessionCalls({
    this.evictedOverflowed = false,
    this.evictionRevision = 0,
  });

  final Map<String, _TrackedToolCallRecord> calls =
      <String, _TrackedToolCallRecord>{};
  final Set<String> evictedCallIds = <String>{};
  bool evictedOverflowed;
  int evictionRevision;
}

/// Bounded per-session accumulator of tool-call kinds and candidate paths
/// observed on `tool_call`, `tool_call_update`, and `tool_call_content_chunk`
/// notifications.
///
/// Evicted tool-call IDs are retained in a per-session bounded LRU set so
/// brand-new calls after [maxTrackedCalls] continue to work normally while
/// previously evicted IDs remain fail-closed if they reappear. Only if the
/// evicted-ID set itself overflows [maxEvictedToolCallIds] does the session
/// fall back to fail-closed for untracked IDs. Total tracked sessions are
/// similarly bounded by [maxTrackedSessions].
final class AcpToolCallPathTracker {
  /// Creates a bounded tool-call path tracker.
  AcpToolCallPathTracker({
    this.maxTrackedCalls = kAcpMaxTrackedToolCalls,
    this.maxEvictedToolCallIds = kAcpMaxEvictedToolCallIds,
    this.maxTrackedSessions = kAcpMaxTrackedSessions,
    this.maxEvictedSessions = kAcpMaxEvictedSessions,
  });

  /// Maximum tool calls retained per session before oldest entries evict.
  final int maxTrackedCalls;

  /// Maximum evicted tool-call IDs remembered per session before falling back
  /// to session-wide fail-closed for untracked IDs.
  final int maxEvictedToolCallIds;

  /// Maximum sessions retained concurrently before the least-recently-used
  /// session evicts.
  final int maxTrackedSessions;

  /// Maximum evicted session IDs remembered as fail-closed.
  final int maxEvictedSessions;

  final Map<String, _TrackedSessionCalls> _sessions =
      <String, _TrackedSessionCalls>{};
  final Set<String> _evictedSessions = <String>{};
  var _revision = 0;
  var _sessionEvictionRevision = 0;

  /// Number of sessions currently held in the active LRU table.
  @visibleForTesting
  int get trackedSessionCount => _sessions.length;

  _TrackedSessionCalls _touchSession(String sessionId) {
    final existing = _sessions.remove(sessionId);
    if (existing != null) {
      _sessions[sessionId] = existing;
      return existing;
    }
    final wasEvictedSession = _evictedSessions.remove(sessionId);
    final created = _TrackedSessionCalls(
      evictedOverflowed: wasEvictedSession,
      evictionRevision: wasEvictedSession ? _sessionEvictionRevision : 0,
    );
    _sessions[sessionId] = created;
    while (_sessions.length > maxTrackedSessions) {
      final oldestSessionId = _sessions.keys.first;
      _sessions.remove(oldestSessionId);
      _evictedSessions
        ..remove(oldestSessionId)
        ..add(oldestSessionId);
      _sessionEvictionRevision = ++_revision;
      while (_evictedSessions.length > maxEvictedSessions) {
        _evictedSessions.remove(_evictedSessions.first);
      }
    }
    return created;
  }

  void _evictOverflowCalls(_TrackedSessionCalls session) {
    while (session.calls.length > maxTrackedCalls) {
      final oldestCallId = session.calls.keys.first;
      session.calls.remove(oldestCallId);
      session.evictionRevision = ++_revision;
      if (maxEvictedToolCallIds <= 0) {
        session.evictedOverflowed = true;
        continue;
      }
      session.evictedCallIds.remove(oldestCallId);
      session.evictedCallIds.add(oldestCallId);
      if (session.evictedCallIds.length > maxEvictedToolCallIds) {
        session.evictedCallIds.remove(session.evictedCallIds.first);
        session.evictedOverflowed = true;
      }
    }
  }

  /// Records a `tool_call` or `tool_call_update` for [sessionId].
  void observe(
    String sessionId,
    AcpToolCallUpdate update, {
    bool isPosix = true,
  }) {
    if (sessionId.isEmpty || update.toolCallId.isEmpty) return;
    final session = _touchSession(sessionId);
    final previous = session.calls.remove(update.toolCallId)?.state;
    final wasEvictedCall =
        previous == null &&
        (session.evictedCallIds.remove(update.toolCallId) ||
            session.evictedOverflowed);
    final mergedPaths = AcpPermissionPolicyEvaluator.extractChangedPaths(
      update,
      trackedPaths: previous?.changedPaths,
      trackedUnknown: (previous?.pathsUnknown ?? false) || wasEvictedCall,
      trackedKind: previous?.toolKind,
      isPosix: isPosix,
    );
    final nextHasNonReadKind =
        (previous?.hasNonReadKind ?? false) ||
        wasEvictedCall ||
        (update.toolKind != null &&
            !AcpPermissionPolicyEvaluator.isReadKind(update.toolKind));
    final nextHasMutationContent =
        (previous?.hasMutationContent ?? false) ||
        wasEvictedCall ||
        AcpPermissionPolicyEvaluator.contentHasMutation(update.content);
    session.calls[update.toolCallId] = _TrackedToolCallRecord(
      AcpTrackedToolCallState(
        toolKind: update.toolKind ?? previous?.toolKind,
        changedPaths: mergedPaths ?? const <String>[],
        pathsUnknown: mergedPaths == null,
        hasNonReadKind: nextHasNonReadKind,
        hasMutationContent: nextHasMutationContent,
      ),
      ++_revision,
    );
    _evictOverflowCalls(session);
  }

  /// Records an incremental ACP v2 `tool_call_content_chunk` for [sessionId].
  ///
  /// Diff chunks contribute their mutated paths; unclassifiable or uncheckable
  /// chunks mark the tool call fail-closed (`pathsUnknown: true`).
  void observeContentChunk(
    String sessionId,
    AcpToolCallContentChunkUpdate update, {
    bool isPosix = true,
  }) {
    if (sessionId.isEmpty || update.toolCallId.isEmpty) return;
    final session = _touchSession(sessionId);
    final previous = session.calls.remove(update.toolCallId)?.state;
    final wasEvictedCall =
        previous == null &&
        (session.evictedCallIds.remove(update.toolCallId) ||
            session.evictedOverflowed);
    final mergedPaths =
        AcpPermissionPolicyEvaluator.extractChangedPathsFromContentItem(
          update.content,
          trackedPaths: previous?.changedPaths,
          trackedUnknown: (previous?.pathsUnknown ?? false) || wasEvictedCall,
          isPosix: isPosix,
        );
    final nextHasMutationContent =
        (previous?.hasMutationContent ?? false) ||
        wasEvictedCall ||
        AcpPermissionPolicyEvaluator.contentHasMutation([update.content]);
    session.calls[update.toolCallId] = _TrackedToolCallRecord(
      AcpTrackedToolCallState(
        toolKind: previous?.toolKind,
        changedPaths: mergedPaths ?? const <String>[],
        pathsUnknown: mergedPaths == null,
        hasNonReadKind: (previous?.hasNonReadKind ?? false) || wasEvictedCall,
        hasMutationContent: nextHasMutationContent,
      ),
      ++_revision,
    );
    _evictOverflowCalls(session);
  }

  /// Monotonic revision for [toolCallId] in [sessionId], changing whenever the
  /// tracked call is created, updated, evicted, or cleared.
  int revisionFor(String sessionId, String toolCallId) {
    if (sessionId.isEmpty || toolCallId.isEmpty) return 0;
    final session = _sessions[sessionId];
    if (session != null) {
      final record = session.calls[toolCallId];
      if (record != null) return record.revision;
      if (session.evictedOverflowed ||
          session.evictedCallIds.contains(toolCallId)) {
        return session.evictionRevision;
      }
      return 0;
    }
    if (_evictedSessions.contains(sessionId)) {
      return _sessionEvictionRevision;
    }
    return 0;
  }

  /// Looks up tracked state for [toolCallId] in [sessionId].
  ///
  /// Returns a fail-closed unknown state if [toolCallId] was evicted from this
  /// session, this session's evicted-ID table overflowed, or [sessionId]
  /// itself was evicted due to the session cap.
  AcpTrackedToolCallState? lookup(String sessionId, String toolCallId) {
    if (sessionId.isEmpty || toolCallId.isEmpty) return null;
    final session = _sessions.remove(sessionId);
    if (session != null) {
      // Touch session on lookup so active sessions stay hot in the LRU.
      _sessions[sessionId] = session;
      final found = session.calls[toolCallId];
      if (found != null) return found.state;
      if (session.evictedCallIds.contains(toolCallId) ||
          session.evictedOverflowed) {
        return AcpTrackedToolCallState(
          pathsUnknown: true,
          hasNonReadKind: true,
          hasMutationContent: true,
        );
      }
      return null;
    }
    if (_evictedSessions.contains(sessionId)) {
      return AcpTrackedToolCallState(
        pathsUnknown: true,
        hasNonReadKind: true,
        hasMutationContent: true,
      );
    }
    return null;
  }

  /// Clears tracked state for [sessionId].
  void clearSession(String sessionId) {
    _sessions.remove(sessionId);
    _evictedSessions.remove(sessionId);
  }

  /// Clears all tracked state.
  void clear() {
    _sessions.clear();
    _evictedSessions.clear();
  }
}
